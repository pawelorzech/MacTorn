import XCTest
@testable import MacTorn

@MainActor
final class AppStateTests: XCTestCase {
    func testDelayedKeyInfoFailureCannotOverwriteNewAccountHealth() async {
        let session = SuspendedAccountFailureSession()
        let app = AppState(session: session, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        app.apiKey = "account-a"
        let old = Task { await app.loadKeyInfoIfNeeded() }
        await session.waitForRequest()
        app.apiKey = "account-b"
        app.requester.health.record(endpointID: "key.info", outcome: .ok, latencyMs: 1, responseBytes: 100)
        let newHealth = app.requester.health.latest(for: "key.info")
        await session.finish()
        await old.value
        XCTAssertEqual(app.requester.health.latest(for: "key.info"), newHealth)
        XCTAssertNil(app.requester.keyInfo)
    }

    func testCancelledNonCooperativeValidationLeavesValidatingState() async {
        let session = SuspendedKeyValidationSession()
        let app = AppState(session: session, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        let pending = Task { await app.validateKey("typed-key") }
        await session.waitForRequests(1)
        pending.cancel()
        await session.finish(0)
        await pending.value
        XCTAssertEqual(app.keyValidation, .idle)
        XCTAssertNil(app.requester.keyInfo)
    }

    func testDelayedFactionFailureCannotOverwriteNewAccountHealth() async {
        let session = SuspendedAccountFailureSession()
        let app = AppState(session: session, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        app.apiKey = "account-a"
        let identity = app.accountSession.identity
        let old = Task { await app.fetchFactionData() }
        await session.waitForRequest()
        app.apiKey = "account-b"
        app.requester.health.record(endpointID: "faction.basic", outcome: .ok, latencyMs: 1, responseBytes: 100)
        let newHealth = app.requester.health.latest(for: "faction.basic")
        await session.finish()
        await old.value
        XCTAssertEqual(app.requester.health.latest(for: "faction.basic"), newHealth)
    }

    func testEditingKeyWhileValidationIsPendingDiscardsItsResult() async {
        let session = SuspendedKeyValidationSession()
        let app = AppState(session: session, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        let pending = Task { await app.validateKey("typed-key-a") }
        await session.waitForRequests(1)
        app.keyValidation = .idle // Settings invalidates the result as the field is edited.
        await session.finish(0)
        await pending.value
        XCTAssertEqual(app.keyValidation, .idle)
        XCTAssertNil(app.requester.keyInfo)
    }

    func testOlderValidationCannotReplaceANewerValidationResult() async {
        let session = SuspendedKeyValidationSession()
        let app = AppState(session: session, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        let first = Task { await app.validateKey("typed-key-a") }
        await session.waitForRequests(1)
        let second = Task { await app.validateKey("typed-key-b") }
        await session.waitForRequests(2)
        await session.finish(1)
        await second.value
        let newest = app.keyValidation
        await session.finish(0)
        await first.value
        XCTAssertEqual(app.keyValidation, newest)
        guard case .success(let result) = newest else { return XCTFail("second validation must succeed") }
        XCTAssertEqual(result.playerID, 43)
    }

    var mockSession: MockNetworkSession!
    var appState: AppState!
    var testDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = .createMockDefaults()
        mockSession = MockNetworkSession()
        appState = AppState(session: mockSession, defaults: testDefaults)
        // Clear any persisted data
        testDefaults.removeObject(forKey: "apiKey")
        testDefaults.removeObject(forKey: "watchlist")
        testDefaults.removeObject(forKey: "notificationRules")
    }

    override func tearDown() async throws {
        appState.stopPolling()
        appState = nil
        mockSession = nil
        try await super.tearDown()
    }

    // MARK: - Reconnect refresh

    /// Nothing goes out while offline, and the offline attempt must not use up the 3-second
    /// manual-refresh debounce: the reconnect edge refreshes at once, at the same clock instant.
    func testRefreshWaitsForConnectivityThenGoesOutImmediatelyOnReconnect() async {
        let conn = ControllableConnectivity(connected: false)
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: conn, defaults: .createMockDefaults(),
                           time: MutableTimeSource())
        defer { app.stopPolling() }
        app.apiKey = "valid_key"
        app.requester.testKeyInfo = TornKeyInfo.testFixture()

        app.refreshNow()
        await settle()
        XCTAssertTrue(mock.seenURLs.isEmpty, "an offline refresh must not send anything")

        conn.restore()
        let sent = await eventually { mock.userPollCount == 1 }
        XCTAssertTrue(sent, "a restored connection refreshes immediately")
    }

    // MARK: - Permanent key error halts polling

    /// Drives the real halt path: Torn answers HTTP 200 with a code-2 envelope.
    private func haltPollingWithRejectedKey(_ app: AppState, _ mock: MockNetworkSession) async throws {
        app.requester.testKeyInfo = TornKeyInfo.testFixture()
        try mock.setSuccessResponse(json: ["code": 2, "error": "Incorrect key"])
        app.fetchData()
        let halted = await eventually { app.keyHalted }
        XCTAssertTrue(halted, "a code-2 error must halt polling")
    }

    func testAHaltedAppIssuesNoRequests() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        defer { app.stopPolling() }
        app.apiKey = "key"
        try await haltPollingWithRejectedKey(app, mock)
        await settle()
        let sentBeforeRestart = mock.seenURLs.count

        app.startPolling()
        app.refreshNow()
        await settle()

        XCTAssertEqual(mock.seenURLs.count, sentBeforeRestart, "a halted key must not be retried")
    }

    func testEnteringANewKeyResumesPollingAfterAHalt() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: ControllableConnectivity(), defaults: .createMockDefaults(),
                           time: MutableTimeSource())
        defer { app.stopPolling() }
        app.apiKey = "bad_key"
        try await haltPollingWithRejectedKey(app, mock)

        app.apiKey = "fresh_key"
        XCTAssertFalse(app.keyHalted)
        app.requester.testKeyInfo = TornKeyInfo.testFixture()
        try mock.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        let before = mock.userPollCount
        app.refreshNow()

        let polled = await eventually { mock.userPollCount > before }
        XCTAssertTrue(polled, "the new key must be polled")
    }

    func testPermanentKeyErrorHaltsPolling() async throws {
        let conn = ControllableConnectivity(connected: true)
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: conn, defaults: .createMockDefaults())
        app.apiKey = "bad_key"
        app.keyValidation = .validating
        app.player.moneyData = MoneyData(cash: 42)
        try mock.setSuccessResponse(json: ["code": 2, "error": "Incorrect key"]) // HTTP 200 + Torn envelope
        app.startPolling()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(app.keyHalted, "a code-2 error must halt polling")
        XCTAssertNil(app.player.data)
        XCTAssertNil(app.player.moneyData, "revoked credentials must not leave stale account data visible")
        XCTAssertEqual(app.errorMsg, "Incorrect key")
        guard case .failure = app.keyValidation else {
            return XCTFail("a permanently rejected key must invalidate prior validation")
        }
        app.stopPolling()
    }

    func testChangingKeyClearsPreviouslyAuthenticatedAccountData() throws {
        let app = AppState(session: MockNetworkSession(),
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults())
        app.apiKey = "account_a"
        let fullJSON = TornAPIFixtures.validFullResponse()
        let fullData = try TornAPIFixtures.toData(fullJSON)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: fullData)
        app.player.moneyData = MoneyData(cash: 1_000, vault: 2_000)
        app.player.activityEvents = try XCTUnwrap(try JSONDecoder().decode(UserActivityPayload.self, from: fullData).events)
        XCTAssertFalse(app.player.activityEvents.isEmpty)
        app.player.lastUpdated = Date()

        app.apiKey = "account_b"

        XCTAssertNil(app.player.data)
        XCTAssertNil(app.player.moneyData)
        XCTAssertTrue(app.player.activityEvents.isEmpty)
        XCTAssertNil(app.player.lastUpdated)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }

    func testResponseFromPreviousKeyCannotOverwriteCurrentAccount() async throws {
        let delayed = try NonCooperativeDelayedNetworkSession(
            json: TornAPIFixtures.validFullResponse(),
            delay: 0.25
        )
        let app = AppState(session: delayed,
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults())
        app.apiKey = "account_a"
        app.fetchData()
        try await Task.sleep(for: .milliseconds(50))

        app.apiKey = "account_b"
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertNil(app.player.data, "a non-cooperative response for account A must be discarded")
        XCTAssertNil(app.player.lastUpdated)
        XCTAssertFalse(app.isLoading)
    }

    func testKeyValidationFromPreviousKeyCannotOverwriteCurrentAccount() async throws {
        let delayed = try NonCooperativeDelayedNetworkSession(
            json: [
                "info": [
                    "access": [
                        "level": 4, "type": "Full Access",
                        "faction": true, "company": false
                    ],
                    "user": [
                        "id": 42, "faction_id": 100,
                        "company_id": NSNull()
                    ],
                    "selections": [
                        "user": [], "faction": [], "market": [],
                        "property": [], "torn": [], "racing": [],
                        "forum": [], "key": ["info"], "company": []
                    ]
                ]
            ],
            delay: 0.25
        )
        let app = AppState(session: delayed,
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults())
        app.apiKey = "account_a"
        let validation = Task { await app.validateKey() }
        try await Task.sleep(for: .milliseconds(50))

        app.apiKey = "account_b"
        await validation.value

        XCTAssertEqual(app.keyValidation, .idle)
        XCTAssertNil(app.requester.keyInfo)
    }

    // MARK: - API Key Validation Tests

    func testFetchData_emptyAPIKey() async {
        appState.apiKey = ""

        appState.fetchData()

        // Wait for async completion
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(appState.errorMsg, "API Key required")
        XCTAssertNil(appState.player.data)
    }

    // These two used to assert `errorMsg == "Invalid API Key"` and `data == nil` for a
    // transport-level 403/404. That contract was wrong and is now inverted (audit
    // finding C-02): Torn reports a rejected key as HTTP 200 with an `error` envelope,
    // handled by `handlePermanentKeyError`. A 403/404 comes from the edge/CDN and is
    // transient — blaming the key sent users off to regenerate a working one, and
    // clearing `data` blanked every panel until the next poll.

    func testHTTP403IsTreatedAsTransientAndKeepsTheLastGoodSnapshot() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
        XCTAssertNotNil(appState.player.data, "precondition: a good snapshot is on screen")

        mockSession.setHTTPError(statusCode: 403)
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.errorMsg, TornAPIError.httpStatusMessage(403),
                       "an edge/CDN rejection must not be reported as a bad key")
        XCTAssertNotNil(appState.player.data,
                        "a transient HTTP error must not wipe the last good snapshot")
        XCTAssertFalse(appState.keyHalted, "polling must keep running")
    }

    /// Cloudflare's challenge page is a 403 with an HTML body: still the edge, not the key.
    func testHTTP403WithAnEdgeHTMLPageKeepsTheLastGoodSnapshot() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        appState.fetchData()
        let loaded = await eventually { self.appState.player.data != nil }
        XCTAssertTrue(loaded, "precondition: a good snapshot is on screen")

        mockSession.setHTTPError(statusCode: 403)
        mockSession.mockData = Data("<!DOCTYPE html><html><title>Just a moment...</title></html>".utf8)
        appState.fetchData()
        let reported = await eventually { self.appState.errorMsg == TornAPIError.httpStatusMessage(403) }

        XCTAssertTrue(reported, "an edge page must be reported as a transient HTTP failure")
        XCTAssertNotNil(appState.player.data, "an edge page must not wipe the last good snapshot")
        XCTAssertFalse(appState.keyHalted)
    }

    /// Torn v2 with `X-Http-Status-Codes: true` (default from 2027-06-01) answers a rejected key
    /// as HTTP 401 with the same envelope. It must halt exactly like the HTTP 200 form.
    func testHTTP401WithATornEnvelopeHaltsLikeTheHTTP200Rejection() async throws {
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: ControllableConnectivity(), defaults: .createMockDefaults())
        defer { app.stopPolling() }
        app.apiKey = "bad_key"
        app.player.moneyData = MoneyData(cash: 42)
        app.requester.testKeyInfo = TornKeyInfo.testFixture()
        try mock.setTornAPIError(code: 2, message: "Incorrect key", statusCode: 401)
        app.fetchData()

        let halted = await eventually { app.keyHalted }
        XCTAssertTrue(halted, "a 401 carrying code 2 must halt polling")
        XCTAssertNil(app.player.moneyData, "revoked credentials must not leave stale account data visible")
        XCTAssertEqual(app.errorMsg, "Incorrect key")
    }

    // MARK: - Fetch Success Tests

    func testFetchData_success() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.validFullResponse())

        appState.fetchData()

        // Wait for async completion
        try await Task.sleep(for: .seconds(1))

        XCTAssertNotNil(appState.player.data)
        XCTAssertEqual(appState.player.data?.name, "TestPlayer")
        XCTAssertEqual(appState.player.data?.playerId, 123456)
        XCTAssertNil(appState.errorMsg)
        XCTAssertNotNil(appState.player.lastUpdated)
    }

    func testMalformedResponseDoesNotAdvanceLastSuccessfulRefresh() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: ["energy": "not-an-object"])

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertNil(appState.player.lastUpdated)
        XCTAssertEqual(appState.errorMsg, "Unexpected response from Torn.")
        XCTAssertEqual(appState.requester.health.latest(for: "user.fast")?.outcome, .error)
    }

    func testEmptyResponsePreservesLastGoodSnapshotAndTimestamp() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let goodSnapshot = try XCTUnwrap(appState.player.data)
        let goodTimestamp = try XCTUnwrap(appState.player.lastUpdated)

        try mockSession.setSuccessResponse(json: [:])
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.player.data?.playerId, goodSnapshot.playerId)
        XCTAssertEqual(appState.player.data?.name, goodSnapshot.name)
        XCTAssertEqual(appState.player.lastUpdated, goodTimestamp)
        XCTAssertEqual(appState.errorMsg, "Unexpected response from Torn.")
        XCTAssertEqual(appState.requester.health.latest(for: "user.fast")?.outcome, .error)
    }

    func testNetworkErrorMessageNeverEchoesSensitiveLocalizedDescription() async throws {
        appState.apiKey = "valid_key"
        let secret = "TOP_SECRET_API_KEY"
        mockSession.setNetworkError(
            NSError(domain: "test", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "failed https://api.torn.com/user/?key=\(secret)"
            ])
        )

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertNotNil(appState.errorMsg)
        XCTAssertFalse(appState.errorMsg?.contains(secret) == true)
    }

    func testAllRequestPathsRespectInjectedHardCap() async throws {
        let coordinator = PollingCoordinator(hardCapPerMinute: 1)
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        let app = AppState(session: mock,
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults(),
                           pollingCoordinator: coordinator)
        app.apiKey = "valid_key"

        await app.validateKey()
        let countAtCap = mock.requestedURLs.count
        app.addToWatchlist(itemId: 206, name: "Xanax")
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(countAtCap, 1)
        XCTAssertEqual(mock.requestedURLs.count, 1,
                       "market refresh must not bypass the shared per-minute cap")
        XCTAssertEqual(app.watchlist.items.first?.error, TornEndpointDenial.perMinuteCapReached.userExplanation)
    }

    func testInvalidPersistedRefreshIntervalFallsBackToSafeDefault() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(0, forKey: "refreshInterval")

        let app = AppState(session: MockNetworkSession(), defaults: defaults)

        XCTAssertEqual(app.refreshInterval, 30)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 30)
    }

    func testLegacy15SecondPersistedRefreshIntervalMigratesAndPersists30() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(15, forKey: "refreshInterval")

        let app = AppState(session: MockNetworkSession(), defaults: defaults)

        XCTAssertEqual(app.refreshInterval, 30)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 30)
        XCTAssertEqual(app.notificationCoordinator.refreshInterval, 30)
    }

    func testRuntimeRefreshIntervalRejectsUnsafeValue() {
        appState.refreshInterval = -1

        XCTAssertEqual(appState.refreshInterval, 30)
        XCTAssertEqual(testDefaults.integer(forKey: "refreshInterval"), 30)
    }

    // MARK: - Cooldown End-Time Conversion

    /// The whole point of `cooldownEnds`: at fetch time we convert each relative
    /// cooldown duration into an absolute server-time end-timestamp, so countdowns
    /// stay matched to torn.com regardless of Mac↔server clock skew or how long
    /// has passed since the fetch.
    func testFetchData_cooldownEnds_computedFromServerTimestampPlusDuration() async throws {
        let serverTs = 1_730_000_000  // arbitrary, not "now" — proves we use the API value, not Date()
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.responseWithCooldowns(
                timestamp: serverTs,
                drug: 0,
                booster: 3600,
                medical: 1200
            )
        )

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let ends = try XCTUnwrap(appState.player.cooldownEnds)
        XCTAssertEqual(ends.drugEndsAt, 0, "Inactive cooldown (drug=0) should be stored as 0, not anchor+0")
        XCTAssertEqual(ends.boosterEndsAt, serverTs + 3600)
        XCTAssertEqual(ends.medicalEndsAt, serverTs + 1200)
    }

    /// Falls back to local `Date()` if the API response includes neither `server_time`
    /// nor the legacy `timestamp` (partial responses). Don't crash, don't drop the
    /// cooldowns — just lose the clock-skew correction.
    func testFetchData_cooldownEnds_fallbackToLocalNow_whenServerTimestampMissing() async throws {
        appState.apiKey = "valid_key"
        var json = TornAPIFixtures.responseWithCooldowns(
            timestamp: 0,
            drug: 0,
            booster: 600,
            medical: 0
        )
        json.removeValue(forKey: "server_time")
        json.removeValue(forKey: "timestamp")
        try mockSession.setSuccessResponse(json: json)

        let before = Int(Date().timeIntervalSince1970)
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
        let after = Int(Date().timeIntervalSince1970)

        let ends = try XCTUnwrap(appState.player.cooldownEnds)
        XCTAssertGreaterThanOrEqual(ends.boosterEndsAt, before + 600)
        XCTAssertLessThanOrEqual(ends.boosterEndsAt, after + 600)
    }

    /// Regression: the live API anchors on `server_time`, but a response carrying only
    /// the legacy `timestamp` key must still anchor on it (dual-key decode), not fall
    /// back to local `Date()`. Guards the fallback path added alongside the server_time fix.
    func testFetchData_cooldownEnds_anchorsOnLegacyTimestamp_whenServerTimeMissing() async throws {
        let legacyTs = 1_730_000_000  // arbitrary, not "now"
        appState.apiKey = "valid_key"
        var json = TornAPIFixtures.responseWithCooldowns(
            timestamp: 0, drug: 0, booster: 3600, medical: 0
        )
        json.removeValue(forKey: "server_time")
        json["timestamp"] = legacyTs
        try mockSession.setSuccessResponse(json: json)

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let ends = try XCTUnwrap(appState.player.cooldownEnds)
        XCTAssertEqual(ends.boosterEndsAt, legacyTs + 3600,
                       "legacy `timestamp` must anchor cooldowns when `server_time` is absent")
    }

    // MARK: - API v2 user data (own organized crime)

    /// End-to-end: the combined v2 user response flows through `fetchData` into
    /// `organizedCrime`. Guards the fetch→decode→state wiring that replaced the dead
    /// v1 `faction/crimes` (OC 1.0) feature. The mock returns the same body for every
    /// request; the v1 parse degrades gracefully, but `fetchUserV2Data` picks up the OC.
    func testFetchData_populatesOwnOrganizedCrime_fromV2() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.userV2Response())

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let oc = try XCTUnwrap(appState.player.organizedCrime, "v2 organized crime should be parsed")
        XCTAssertEqual(oc.name, "Clinical Precision")
        XCTAssertEqual(oc.difficulty, 8)
        XCTAssertEqual(oc.filledSlots, 2)
        XCTAssertEqual(oc.myProgress(playerId: 2362436), 100)
    }

    /// A bounty in the v2 response lands in `bountiesOnMe` for the alert badge.
    func testFetchData_populatesBountiesOnMe_fromV2() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.userV2Response(bounties: [TornAPIFixtures.bountyOnMe(reward: 3_000_000)])
        )

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.player.bountiesOnMe.count, 1)
        XCTAssertEqual(appState.player.bountiesOnMe.first?.reward, 3_000_000)
    }

    func testMalformedUserV2SectionPreservesLastGoodState() throws {
        let existing = try JSONDecoder().decode(
            Bounty.self,
            from: TornAPIFixtures.toData(TornAPIFixtures.bountyOnMe(reward: 9_000_000))
        )
        appState.player.bountiesOnMe = [existing]
        appState.player.notificationCounts = TornNotifications(messages: 7)

        appState.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .replace(TornNotifications(messages: 2)),
            malformedSelections: ["bounties"]
        ))

        XCTAssertEqual(appState.player.bountiesOnMe, [existing])
        XCTAssertEqual(appState.player.notificationCounts?.messages, 2,
                       "a valid sibling section must still update")
    }

    // MARK: - Bounty notification dedup (#53)

    /// The bug: `notifiedBountyKeys` was an in-memory `Set`, so it was empty at every
    /// launch and every bounty still hanging on the player re-announced itself. Five open
    /// bounties meant five banners, on every single start.
    func testBountyNotification_dedupSurvivesRelaunch() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.userV2Response(bounties: [TornAPIFixtures.bountyOnMe(reward: 3_000_000)])
        )

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let bounty = try XCTUnwrap(appState.player.bountiesOnMe.first)
        let key = "bounty.\(bounty.id)"

        // The fetch consumed the one-shot, so asking again must report "already fired".
        XCTAssertFalse(
            appState.notificationCoordinator.shouldFireOnce(key, epoch: bounty.id),
            "the bounty should have announced itself during the fetch and latched"
        )

        // A second AppState over the SAME defaults is a relaunch. Before this fix the
        // in-memory set started empty here and the bounty fired again.
        let relaunched = AppState(session: MockNetworkSession(), defaults: testDefaults)
        XCTAssertFalse(
            relaunched.notificationCoordinator.shouldFireOnce(key, epoch: bounty.id),
            "dedup must survive a relaunch — this is the whole of #53"
        )
    }

    /// Several new bounties in one poll collapse into one summary banner rather than a
    /// stack of them, the way `flushPendingPriceAlerts()` handles price alerts.
    func testBountyBanner_aggregatesWhenMoreThanOneIsNew() throws {
        let one = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: 1_000_000))
        let two = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: 2_500_000, targetId: 999))

        XCTAssertNil(AppState.bountyBanner(for: []), "nothing new means no banner at all")

        // Amounts are compared through the formatter the banner uses rather than against
        // a hand-written literal, so the test follows any change to the display format.
        let expected = { (v: Int) in TornFormatter.formatNumber(v) }

        let single = try XCTUnwrap(AppState.bountyBanner(for: [one]))
        XCTAssertEqual(single.title, "⚠️ Bounty on you")
        XCTAssertTrue(
            single.body.contains(expected(1_000_000)),
            "single banner keeps the amount, got \(single.body)"
        )

        let summary = try XCTUnwrap(AppState.bountyBanner(for: [one, two]))
        XCTAssertEqual(summary.title, "⚠️ 2 bounties on you")
        XCTAssertTrue(
            summary.body.contains(expected(3_500_000)),
            "summary totals both rewards, got \(summary.body)"
        )
    }

    /// Regression: rewards are untrusted API integers. Recording each bounty as seen
    /// must not be followed by a process trap when their display-only total exceeds Int.
    func testBountyBanner_handlesCombinedRewardsAboveIntMaxAfterDedup() throws {
        let maximum = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: .max))
        let one = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: 1, targetId: 999))
        let fresh = [maximum, one]

        for bounty in fresh {
            XCTAssertTrue(
                appState.notificationCoordinator.shouldFireOnce("bounty.\(bounty.id)", epoch: bounty.id)
            )
        }

        let summary = try XCTUnwrap(AppState.bountyBanner(for: fresh))
        let total = Decimal(Int.max) + 1
        let totalText = TornFormatter.formatNumber(total)
        XCTAssertEqual(summary.body, "$\(totalText) total")

        for bounty in fresh {
            XCTAssertFalse(
                appState.notificationCoordinator.shouldFireOnce("bounty.\(bounty.id)", epoch: bounty.id)
            )
        }
    }

    func testRepeatedBountySnapshotDoesNotOverwriteNewerState() throws {
        let existing = try JSONDecoder().decode(
            Bounty.self,
            from: TornAPIFixtures.toData(TornAPIFixtures.bountyOnMe(reward: 9_000_000))
        )
        let stale = try JSONDecoder().decode(
            Bounty.self,
            from: TornAPIFixtures.toData(TornAPIFixtures.bountyOnMe(reward: 1_000_000))
        )
        appState.player.bountiesOnMe = [existing]
        appState.player.bountiesDataTimestamp = Date(timeIntervalSince1970: 200)

        appState.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .replace([stale]),
            bountiesTimestamp: 200,
            bountiesDelay: 30,
            notifications: .unchanged,
            malformedSelections: []
        ))

        XCTAssertEqual(appState.player.bountiesOnMe, [existing])
        XCTAssertEqual(appState.player.bountiesDataTimestamp, Date(timeIntervalSince1970: 200))
        XCTAssertNotNil(appState.player.bountiesFetchedAt)
        XCTAssertEqual(appState.player.bountiesCacheDelay, 30)
    }

    /// Ranked wars from the dedicated v2 faction endpoint land in `rankedWars`.
    func testFetchData_populatesRankedWars_fromV2Faction() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.rankedWarsResponse())

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertTrue(appState.faction.wars.contains { $0.isActive },
                      "the active ranked war should be parsed from the v2 faction call")
    }

    /// Ranked wars + news are heavy and slow-changing, so back-to-back polls must not
    /// re-fetch them within the 60s throttle — only the first poll hits the endpoint.
    func testFetchData_throttlesFactionV2Calls_withinInterval() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.rankedWarsResponse())

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
        appState.fetchData()  // second poll, well within the 60s window
        try await Task.sleep(for: .seconds(1))

        let rankedWarCalls = mockSession.requestedURLs.filter { $0.path.contains("rankedwars") }.count
        XCTAssertEqual(rankedWarCalls, 1, "the second poll within 60s must not re-fetch ranked wars")
    }

    // MARK: - CooldownEnds.from overflow guard (issue #87)

    /// The ordinary case must be untouched by the guard.
    func testCooldownEndsFrom_normalResponseIsUnchanged() {
        let anchor = 1_786_104_547
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: 3600, medical: 0, booster: 120), anchor: anchor)

        XCTAssertEqual(ends.drugEndsAt, anchor + 3600)
        XCTAssertEqual(ends.boosterEndsAt, anchor + 120)
        XCTAssertEqual(ends.medicalEndsAt, 0, "an inactive cooldown stays 0")
    }

    /// `anchor + duration` on raw API integers used to trap the process (SIGTRAP,
    /// exit 133). An unusable number must degrade that cooldown to "not active"
    /// rather than crash a display-only menu bar app.
    func testCooldownEndsFrom_hugeDurationDoesNotTrap() {
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: Int.max, medical: 0, booster: 0),
            anchor: 1_786_104_547)

        XCTAssertEqual(ends.drugEndsAt, 0, "overflow degrades to the not-active sentinel")
    }

    /// Every operand comes from the same untrusted payload, so the anchor can be
    /// hostile too — and all three cooldowns must be guarded, not just the first.
    func testCooldownEndsFrom_hugeAnchorDoesNotTrap() {
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: 60, medical: 60, booster: 60), anchor: Int.max)

        XCTAssertEqual(ends.drugEndsAt, 0)
        XCTAssertEqual(ends.boosterEndsAt, 0)
        XCTAssertEqual(ends.medicalEndsAt, 0)
    }

    /// Underflow is the same defect with the sign flipped.
    func testCooldownEndsFrom_negativeAnchorDoesNotTrap() {
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: Int.min, medical: 0, booster: 0), anchor: -1)

        XCTAssertEqual(ends.drugEndsAt, 0, "drug is guarded by duration > 0 before the add")
    }

    /// One bad cooldown must not take the other two with it — the guard is per field.
    func testCooldownEndsFrom_overflowIsIsolatedPerCooldown() {
        let anchor = 1_786_104_547
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: Int.max, medical: 300, booster: 600), anchor: anchor)

        XCTAssertEqual(ends.drugEndsAt, 0, "the bad one degrades")
        XCTAssertEqual(ends.medicalEndsAt, anchor + 300, "the good ones survive")
        XCTAssertEqual(ends.boosterEndsAt, anchor + 600)
    }

    /// A degraded cooldown must read as inactive to every consumer, not as an
    /// end-timestamp in 1970.
    func testCooldownEndsFrom_degradedCooldownReadsAsInactive() {
        let ends = CooldownEnds.from(
            cooldowns: Cooldowns(drug: Int.max, medical: 0, booster: 0),
            anchor: 1_786_104_547)
        let now = Date(timeIntervalSince1970: 1_786_104_547)

        XCTAssertEqual(ends.remainingSeconds(.drug, at: now), 0)
        XCTAssertNil(ends.soonestActive(at: now), "nothing is counting down")
    }

    // MARK: - CooldownEnds.merged (pure model)

    /// Per-poll jitter ≤ tolerance keeps the previously pinned `endsAt`. Without this,
    /// every poll re-derives `endsAt = serverTimestamp + cooldowns.{kind}`, and any
    /// ±1–3 s wobble in the API integers or in network latency reshuffles the
    /// displayed countdown — Paweł sees this as the menu bar jumping each ~30 s.
    func testCooldownEndsMerged_keepsOldWhenWithinTolerance() {
        let pinned = CooldownEnds(drugEndsAt: 1000, boosterEndsAt: 2000, medicalEndsAt: 3000)
        let jittered = CooldownEnds(drugEndsAt: 1002, boosterEndsAt: 1998, medicalEndsAt: 3001)

        let merged = pinned.merged(with: jittered)

        XCTAssertEqual(merged.drugEndsAt, 1000, "drug within ±3 s → keep pinned")
        XCTAssertEqual(merged.boosterEndsAt, 2000, "booster within ±3 s → keep pinned")
        XCTAssertEqual(merged.medicalEndsAt, 3000, "medical within ±3 s → keep pinned")
    }

    /// Beyond tolerance the cooldown was almost certainly reset (new booster taken,
    /// drug applied, medical cooldown after a hospital trip). Adopt the new value
    /// or the menu bar would freeze on a stale `endsAt`.
    func testCooldownEndsMerged_replacesWhenBeyondTolerance() {
        let pinned = CooldownEnds(drugEndsAt: 1000, boosterEndsAt: 2000, medicalEndsAt: 3000)
        let reset  = CooldownEnds(drugEndsAt: 5000, boosterEndsAt: 2004, medicalEndsAt: 3000)

        let merged = pinned.merged(with: reset)

        XCTAssertEqual(merged.drugEndsAt, 5000, "drug jumped 4000 s → adopt new")
        XCTAssertEqual(merged.boosterEndsAt, 2004, "booster +4 s → outside tolerance, adopt new")
        XCTAssertEqual(merged.medicalEndsAt, 3000, "medical unchanged → keep")
    }

    /// `0 → nonzero` means a cooldown just started; we want the menu bar to start
    /// counting down immediately, not pin to the `0`.
    func testCooldownEndsMerged_zeroToNonzero_takesNew() {
        let inactive = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 0, medicalEndsAt: 0)
        let started  = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 5400, medicalEndsAt: 0)

        let merged = inactive.merged(with: started)

        XCTAssertEqual(merged.boosterEndsAt, 5400)
    }

    /// `nonzero → 0` means the cooldown ended (server stopped reporting it); the
    /// pin must release so we don't keep showing a phantom countdown.
    func testCooldownEndsMerged_nonzeroToZero_takesNew() {
        let pinned   = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 5400, medicalEndsAt: 0)
        let inactive = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 0, medicalEndsAt: 0)

        let merged = pinned.merged(with: inactive)

        XCTAssertEqual(merged.boosterEndsAt, 0)
    }

    /// Custom tolerance lets callers tune the pin sensitivity if Torn's API jitter
    /// turns out to be larger than the 3 s default in practice.
    func testCooldownEndsMerged_respectsCustomTolerance() {
        let pinned = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 2000, medicalEndsAt: 0)
        let drift  = CooldownEnds(drugEndsAt: 0, boosterEndsAt: 2008, medicalEndsAt: 0)

        XCTAssertEqual(pinned.merged(with: drift, toleranceSeconds: 3).boosterEndsAt, 2008,
                       "8 s > 3 s default → replace")
        XCTAssertEqual(pinned.merged(with: drift, toleranceSeconds: 10).boosterEndsAt, 2000,
                       "8 s ≤ 10 s relaxed → keep pinned")
    }

    // MARK: - Cooldown end-time pinning across polls (integration)

    /// End-to-end: simulate two consecutive polls where the server's `(timestamp,
    /// cooldowns.booster)` pair wobbles by 2 s — the boundary case where the second
    /// poll computes a slightly different `endsAt` than the first. AppState must
    /// keep the original pinned `endsAt` so the menu bar countdown does not jump.
    func testFetchData_cooldownEnds_pinnedAcrossPollsWithinTolerance() async throws {
        appState.apiKey = "valid_key"

        // Poll 1: serverTimestamp = T, booster = 3600 → endsAt = T + 3600
        let firstTs = 1_730_000_000
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.responseWithCooldowns(
                timestamp: firstTs, drug: 0, booster: 3600, medical: 0
            )
        )
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
        let firstEndsAt = try XCTUnwrap(appState.player.cooldownEnds?.boosterEndsAt)
        XCTAssertEqual(firstEndsAt, firstTs + 3600)

        // Poll 2 ~30 s later, but booster was rounded by API such that the recomputed
        // endsAt is 2 s earlier (typical integer-truncation jitter).
        // serverTimestamp += 30, booster = 3568 → fresh endsAt = T + 30 + 3568 = T + 3598
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.responseWithCooldowns(
                timestamp: firstTs + 30, drug: 0, booster: 3568, medical: 0
            )
        )
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        let secondEndsAt = try XCTUnwrap(appState.player.cooldownEnds?.boosterEndsAt)
        XCTAssertEqual(secondEndsAt, firstEndsAt,
                       "Within ±3 s tolerance, the pinned endsAt must survive the next poll")
    }

    /// If the second poll diverges beyond tolerance (cooldown was reset / new booster
    /// taken), the pin must release and the new `endsAt` take over. Otherwise the
    /// menu bar would freeze on a stale value forever.
    func testFetchData_cooldownEnds_replacedAcrossPollsWhenCooldownReset() async throws {
        appState.apiKey = "valid_key"

        let firstTs = 1_730_000_000
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.responseWithCooldowns(
                timestamp: firstTs, drug: 0, booster: 600, medical: 0
            )
        )
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(appState.player.cooldownEnds?.boosterEndsAt, firstTs + 600)

        // Poll 2: user took a new booster — fresh endsAt is far in the future.
        try mockSession.setSuccessResponse(
            json: TornAPIFixtures.responseWithCooldowns(
                timestamp: firstTs + 30, drug: 0, booster: 18000, medical: 0
            )
        )
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.player.cooldownEnds?.boosterEndsAt, firstTs + 30 + 18000,
                       "Reset detected (>3 s gap) → adopt the new endsAt instead of pinning")
    }

    func testFetchData_tornAPIRateLimit() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setTornAPIError(code: 5, message: "Too many requests")

        appState.fetchData()

        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.errorMsg, "Too many requests — backing off.")
        XCTAssertEqual(mockSession.requestedURLs.count, 1,
                       "a rate-limited main response must not fan out optional requests")
        XCTAssertTrue(appState.requester.isPaused("forum.thread"),
                      "Torn's per-user rate limit must pause independent forum polling too")
    }

    /// With `X-Http-Status-Codes: true` Torn answers a rate limit as HTTP 429 plus the envelope.
    /// The whole path must end in a 60 s pause on the account, and the header must have gone out.
    func testHTTP429WithCode5PausesTheAccountForAMinute() async throws {
        appState.apiKey = "valid_key"
        appState.requester.testKeyInfo = TornKeyInfo.testFixture()
        try mockSession.setTornAPIError(code: 5, message: "Too many requests", statusCode: 429)

        appState.fetchData()
        let paused = await eventually { appState.requester.isPaused("forum.thread") }

        XCTAssertTrue(paused)
        XCTAssertEqual(appState.errorMsg, "Too many requests — backing off.")
        guard case .paused(let until, let reason)? = appState.requester.denial("forum.thread") else {
            return XCTFail("forum.thread should be paused")
        }
        XCTAssertEqual(reason, .rateLimit)
        XCTAssertEqual(until.timeIntervalSinceNow, 60, accuracy: 5)
    }

    func testRequesterSendsTheStatusCodesHeaderOnV2Fetches() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setTornAPIErrorV2(code: 5, message: "Too many requests")

        _ = await appState.requester.fetch("market.item", parameter: 1) { _, _ in 1 }

        let sent = try XCTUnwrap(mockSession.seenRequests.first { $0.url?.path.hasPrefix("/v2/") == true })
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Http-Status-Codes"), "true")
    }

    func testFetchData_permissionErrorRefreshesCapabilitiesWithoutInvalidatingKey() async throws {
        appState.apiKey = "valid_but_limited_key"
        try mockSession.setTornAPIError(code: 16, message: "Access level too low")

        appState.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertFalse(appState.keyHalted)
        XCTAssertEqual(appState.errorMsg, "Access level too low")
        XCTAssertLessThanOrEqual(mockSession.requestedURLs.count, 3,
                                 "a persistent code 16 must not create a capability-refresh loop")
    }

    // MARK: - Network Error Tests

    func testFetchData_networkError() async throws {
        appState.apiKey = "valid_key"
        mockSession.setNetworkError(MockNetworkError.connectionFailed)

        appState.fetchData()

        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.errorMsg, "Network request failed. Please try again.")
    }

    // MARK: - HTTP Error Tests

    func testFetchData_HTTP500() async throws {
        appState.apiKey = "valid_key"
        mockSession.setHTTPError(statusCode: 500)

        appState.fetchData()

        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(appState.errorMsg, TornAPIError.httpStatusMessage(500))
    }

    // MARK: - Notification Rules Tests

    func testSaveNotificationRules() {
        let rule = NotificationRule(
            id: "test_rule",
            barType: .energy,
            threshold: 80,
            enabled: true,
            soundName: "default"
        )
        appState.notificationRules = [rule]
        appState.saveNotificationRules()

        // Reload
        appState.loadNotificationRules()

        XCTAssertEqual(appState.notificationRules.count, 1)
        XCTAssertEqual(appState.notificationRules.first?.id, "test_rule")
    }

    // MARK: - Refresh Now Tests

    func testRefreshNow_debouncesBurstAndAcceptsBoundaryAtThreeSeconds() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableTimeSource(start)
        let mock = MockNetworkSession()
        try? mock.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        let app = AppState(session: mock, connectivity: ControllableConnectivity(connected: true),
                           defaults: .createMockDefaults(), time: clock)
        defer { app.stopPolling() }
        app.apiKey = "debounce-\(UUID().uuidString)"
        // This test isolates the three-second manual debounce; first-session capability
        // ordering is covered by FirstPollOrderingTests.
        app.requester.testKeyInfo = TornKeyInfo.testFixture()

        app.refreshNow()
        app.refreshNow()
        let first = await eventually { mock.userPollCount >= 1 }
        XCTAssertTrue(first)
        await settle()
        XCTAssertEqual(mock.userPollCount, 1, "a held shortcut must not start another poll")

        clock.advance(2.999)
        app.refreshNow()
        await settle()
        XCTAssertEqual(mock.userPollCount, 1, "the debounce remains closed before 3 seconds")

        clock.set(start.addingTimeInterval(3))
        app.refreshNow()
        let second = await eventually { mock.userPollCount == 2 }
        XCTAssertTrue(second, "the boundary at 3 seconds accepts a new poll")
    }

    func testRefreshNow_newAccountBypassesPreviousAccountsDebounce() async {
        let mock = MockNetworkSession()
        let app = AppState(session: mock, connectivity: ControllableConnectivity(connected: true),
                           defaults: .createMockDefaults(), time: MutableTimeSource())
        defer { app.stopPolling() }
        app.apiKey = "account-a-\(UUID().uuidString)"
        app.refreshNow()
        let firstHandshake = await eventually { mock.requests(to: "/v2/key/info") == 1 }
        XCTAssertTrue(firstHandshake)

        app.apiKey = "account-b-\(UUID().uuidString)"
        app.refreshNow()

        let secondHandshake = await eventually { mock.requests(to: "/v2/key/info") == 2 }
        XCTAssertTrue(secondHandshake, "saving a different key must refresh immediately at the same clock instant")
    }

    func testOfflineTransportFailureReopensDebounceForReconnect() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let connectivity = ControllableConnectivity(connected: true)
        let service = ControlledHTTPErrorUserSnapshotService()
        defer { service.drain() }
        let firstStarted = expectation(description: "manual poll started")
        let reconnectStarted = expectation(description: "reconnect poll started")
        service.onLoad = { index in
            if index == 0 { firstStarted.fulfill() }
            if index == 1 { reconnectStarted.fulfill() }
        }
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: connectivity,
            defaults: .createMockDefaults(),
            time: clock,
            userSnapshotService: service
        )
        app.apiKey = "transport-offline-\(UUID().uuidString)"

        app.refreshNow()
        await fulfillment(of: [firstStarted], timeout: 1)
        service.fail(index: 0, error: URLError(.notConnectedToInternet))

        for _ in 0..<50 where app.errorMsg != TornAPIError.offline.userMessage {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.errorMsg, TornAPIError.offline.userMessage)

        connectivity.goOffline()
        connectivity.restore()
        // The reconnect poll must start despite the manual refresh moments ago.
        await fulfillment(of: [reconnectStarted], timeout: 1)
        service.complete(index: 1)
        app.stopPolling()
    }

    func testLatestAutomaticOfflineFailureReopensSupersededManualDebounce() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let connectivity = ControllableConnectivity(connected: true)
        let service = ControlledHTTPErrorUserSnapshotService()
        defer { service.drain() }
        let manualStarted = expectation(description: "manual poll started")
        let automaticStarted = expectation(description: "automatic poll started")
        let reconnectStarted = expectation(description: "reconnect poll started")
        service.onLoad = { index in
            if index == 0 { manualStarted.fulfill() }
            if index == 1 { automaticStarted.fulfill() }
            if index == 2 { reconnectStarted.fulfill() }
        }
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: connectivity,
            defaults: .createMockDefaults(),
            time: clock,
            userSnapshotService: service
        )
        app.apiKey = "superseded-offline-\(UUID().uuidString)"

        app.refreshNow()
        await fulfillment(of: [manualStarted], timeout: 1)
        app.fetchData()
        await fulfillment(of: [automaticStarted], timeout: 1)
        service.fail(index: 1, error: URLError(.notConnectedToInternet))

        for _ in 0..<50 where app.errorMsg != TornAPIError.offline.userMessage {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.errorMsg, TornAPIError.offline.userMessage)

        connectivity.goOffline()
        connectivity.restore()
        // The reconnect poll must start despite the superseded manual refresh.
        await fulfillment(of: [reconnectStarted], timeout: 1)

        service.complete(index: 0)
        service.complete(index: 2)
        app.stopPolling()
    }

    func testRefreshNowDoesNotReplaceTheAutomaticPollingTimer() throws {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults()
        )
        app.apiKey = "timer-\(UUID().uuidString)"
        app.startPolling()
        let started = try XCTUnwrap(app.pollTimer.startedAt)

        app.refreshNow()

        XCTAssertEqual(app.pollTimer.startedAt, started,
                      "manual refresh must not cancel and recreate the automatic timer")
        app.stopPolling()
    }

    func testRefreshNowRestoresMissingAutomaticTimerAfterKeyIsSaved() {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults()
        )
        app.apiKey = "timer-restore-\(UUID().uuidString)"
        XCTAssertFalse(app.pollTimer.isRunning)

        app.refreshNow()

        XCTAssertTrue(app.pollTimer.isRunning,
                        "saving a key after polling was stopped must resume automatic polling")
        app.stopPolling()
    }

    func testCancelledPollCleanupCannotHideNewerPollSpinner() async throws {
        let service = ControlledHTTPErrorUserSnapshotService()
        defer { service.drain() }
        let firstStarted = expectation(description: "first poll started")
        let secondStarted = expectation(description: "second poll started")
        service.onLoad = { index in
            if index == 0 { firstStarted.fulfill() }
            if index == 1 { secondStarted.fulfill() }
        }
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            userSnapshotService: service
        )
        app.apiKey = "spinner-\(UUID().uuidString)"

        app.fetchData()
        await fulfillment(of: [firstStarted], timeout: 1)
        app.fetchData()
        await fulfillment(of: [secondStarted], timeout: 1)

        service.complete(index: 0)

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(app.isLoading,
                      "the first poll's delayed cleanup must not hide the second poll's spinner")

        service.complete(index: 1)
        for _ in 0..<100 where app.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(app.isLoading, "the current poll must still clear loading on its error path")
        app.stopPolling()
    }

    // MARK: - Menu Bar Display Tests

    /// Helper: build a fixture from `validFullResponse` with a custom travel/status/cooldowns slice.
    private func fixture(
        travel: [String: Any]? = nil,
        status: [String: Any]? = nil,
        cooldowns: [String: Any]? = nil
    ) -> [String: Any] {
        var json = TornAPIFixtures.validFullResponse()
        if let travel = travel { json["travel"] = travel }
        if let status = status { json["status"] = status }
        if let cooldowns = cooldowns { json["cooldowns"] = cooldowns }
        return json
    }

    private func fetch(_ json: [String: Any]) async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: json)
        appState.fetchData()
        try await Task.sleep(for: .seconds(1))
    }

    func testMenuBarDisplay_traveling() async throws {
        try await fetch(fixture(travel: TornAPIFixtures.travelTraveling))

        guard case .traveling(let destination, let seconds) = appState.player.menuBarDisplay else {
            return XCTFail("Expected .traveling, got \(appState.player.menuBarDisplay)")
        }
        XCTAssertEqual(destination, "Japan")
        // The rendered glyph is derived from the name, so the menu bar still shows the flag.
        XCTAssertEqual(TornDestination.flag(for: destination ?? "", hasPrivateIsland: false), "🇯🇵")
        XCTAssertGreaterThan(seconds, 0)
        XCTAssertLessThanOrEqual(seconds, 600)
    }

    func testMenuBarDisplay_hospitalAbroad() async throws {
        let abroad: [String: Any] = [
            "destination": "Mexico", "timestamp": 0, "departed": 0, "time_left": 0
        ]
        let hospital: [String: Any] = [
            "description": "In hospital", "details": "", "state": "Hospital",
            "until": Int(Date().timeIntervalSince1970) + 600
        ]
        try await fetch(fixture(travel: abroad, status: hospital))

        guard case .hospitalAbroad(let destination, let seconds) = appState.player.menuBarDisplay else {
            return XCTFail("Expected .hospitalAbroad, got \(appState.player.menuBarDisplay)")
        }
        XCTAssertEqual(destination, "Mexico")
        XCTAssertEqual(TornDestination.flag(for: destination ?? "", hasPrivateIsland: false), "🇲🇽")
        XCTAssertGreaterThan(seconds, 500)
        XCTAssertLessThanOrEqual(seconds, 600)
    }

    func testMenuBarDisplay_hospitalAtHome() async throws {
        let hospital: [String: Any] = [
            "description": "In hospital", "details": "", "state": "Hospital",
            "until": Int(Date().timeIntervalSince1970) + 300
        ]
        try await fetch(fixture(status: hospital))

        guard case .hospitalAtHome(let seconds) = appState.player.menuBarDisplay else {
            return XCTFail("Expected .hospitalAtHome, got \(appState.player.menuBarDisplay)")
        }
        XCTAssertGreaterThan(seconds, 200)
        XCTAssertLessThanOrEqual(seconds, 300)
    }

    func testMenuBarDisplay_jail() async throws {
        let jail: [String: Any] = [
            "description": "In jail", "details": "", "state": "Jail",
            "until": Int(Date().timeIntervalSince1970) + 450
        ]
        try await fetch(fixture(status: jail))

        guard case .jail(let seconds) = appState.player.menuBarDisplay else {
            return XCTFail("Expected .jail, got \(appState.player.menuBarDisplay)")
        }
        XCTAssertGreaterThan(seconds, 350)
        XCTAssertLessThanOrEqual(seconds, 450)
    }

    func testMenuBarDisplay_idleSoonestCooldown() async throws {
        // Medical (60s) is soonest — drug 300, booster 1200
        try await fetch(fixture(cooldowns: ["drug": 300, "booster": 1200, "medical": 60]))

        guard case .cooldown(let kind, let seconds) = appState.player.menuBarDisplay else {
            return XCTFail("Expected .cooldown, got \(appState.player.menuBarDisplay)")
        }
        XCTAssertEqual(kind, .medical)
        XCTAssertEqual(kind.emoji, "🩹")
        XCTAssertGreaterThan(seconds, 50)
        XCTAssertLessThanOrEqual(seconds, 60)
    }

    func testMenuBarDisplay_idleNoCooldowns_fallsBack() async throws {
        try await fetch(TornAPIFixtures.validFullResponse()) // all cooldowns 0, status Okay, in Torn

        XCTAssertEqual(appState.player.menuBarDisplay, .fallbackIcon)
    }

    func testMenuBarDisplay_travelingBeatsHospital() async throws {
        // Player is traveling; even with hospital status, travel takes priority.
        let hospital: [String: Any] = [
            "description": "In hospital", "details": "", "state": "Hospital",
            "until": Int(Date().timeIntervalSince1970) + 600
        ]
        try await fetch(fixture(travel: TornAPIFixtures.travelTraveling, status: hospital))

        if case .traveling = appState.player.menuBarDisplay { /* ok */ }
        else { XCTFail("Expected .traveling to win, got \(appState.player.menuBarDisplay)") }
    }

    // MARK: - ISC-15.1: daily-row-limit pauses only the offending row source

    /// A code-14 "daily read limit" on the fan-out pauses the row-based sources
    /// (`user.activity`, `faction.news`) but NOT the point-in-time `faction.basic` that
    /// drives the chain alert.
    func testDailyRowLimitPausesOnlyRowSources() async throws {
        let clock = MutableTimeSource()
        let mock = try DailyRowLimitNetworkSession()
        let state = AppState(session: mock,
                             connectivity: ControllableConnectivity(connected: true),
                             defaults: .createMockDefaults(),
                             time: clock)
        state.apiKey = "sample-value"

        state.fetchData()
        try await Task.sleep(for: .seconds(1))

        XCTAssertTrue(state.requester.isPaused("user.activity"), "activity should pause on code 14")
        XCTAssertTrue(state.requester.isPaused("faction.news"), "faction news should pause on code 14")
        XCTAssertFalse(state.requester.isPaused("faction.basic"),
                       "point-in-time faction/chain must keep running")
        state.stopPolling()
    }

    /// The pause re-arms once its window elapses (driven by the injected clock).
    func testRowSourcePauseReArmsAfterWindow() async throws {
        let clock = MutableTimeSource()
        let mock = try DailyRowLimitNetworkSession()
        let state = AppState(session: mock,
                             connectivity: ControllableConnectivity(connected: true),
                             defaults: .createMockDefaults(),
                             time: clock)
        state.apiKey = "sample-value"

        state.fetchData()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(state.requester.isPaused("user.activity"))

        clock.advance(3601)   // just past the 1 h pause window
        XCTAssertFalse(state.requester.isPaused("user.activity"), "pause should re-arm after the window")
        state.stopPolling()
    }

    // MARK: - F-02: endpoint health across the poll fan-out

    /// A successful poll records health for every fan-out endpoint, not just the fast poll.
    func testFetchDataRecordsHealthForFanOutEndpoints() async throws {
        let session = try FanOutSuccessNetworkSession()
        let state = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults()
        )
        state.apiKey = "valid_key"

        state.fetchData()
        try await Task.sleep(for: .seconds(1))

        for id in ["user.fast", "faction.basic", "user.v2", "user.activity",
                   "faction.rankedwars", "faction.news"] {
            XCTAssertEqual(state.requester.health.latest(for: id)?.outcome, .ok,
                           "health should be recorded (ok) for \(id)")
        }
    }

    /// A successful stocks-metadata fetch records endpoint health (F-02 completion).
    func testFetchStocksMetadataRecordsHealth() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.stocksData)

        await appState.fetchStocksMetadata()

        XCTAssertEqual(appState.requester.health.latest(for: "torn.stocks")?.outcome, .ok)
    }

    // MARK: - ISC-18: OC-ready dedup routed through the coordinator (persistent)

    /// OC-ready fires once per distinct OC id, and the dedup survives a relaunch (the old
    /// in-memory `previousOCReadyId` re-alerted after restart). A new OC id re-arms.
    func testOCReadyDedupIsPerIdAndPersistsAcrossRestart() {
        let defaults = UserDefaults.createMockDefaults()
        let mock = MockNetworkSession()
        let state = AppState(session: mock,
                             connectivity: ControllableConnectivity(connected: true),
                             defaults: defaults)

        let now = Int(Date().timeIntervalSince1970)
        let ready5 = OrganizedCrime2(id: 5, name: "Test OC", readyAt: now - 10)

        XCTAssertTrue(state.shouldNotifyOCReady(ready5), "first ready id should fire")
        XCTAssertFalse(state.shouldNotifyOCReady(ready5), "the same id should be suppressed")

        let planning = OrganizedCrime2(id: 7, name: "Planning", readyAt: now + 3600)
        XCTAssertFalse(state.shouldNotifyOCReady(planning), "a not-ready OC never fires")
        XCTAssertFalse(state.shouldNotifyOCReady(nil), "nil OC never fires")

        // Relaunch on the same store: id 5 stays deduped; a new OC id re-arms.
        let relaunched = AppState(session: mock,
                                  connectivity: ControllableConnectivity(connected: true),
                                  defaults: defaults)
        XCTAssertFalse(relaunched.shouldNotifyOCReady(ready5), "dedup persists across restart")
        let ready6 = OrganizedCrime2(id: 6, name: "New OC", readyAt: now - 10)
        XCTAssertTrue(relaunched.shouldNotifyOCReady(ready6), "a new OC id re-arms")
    }
}

private actor SuspendedKeyValidationSession: NetworkSession {
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private var requests = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let index = requests
        requests += 1
        await withCheckedContinuation { continuations[index] = $0 }
        let data = Data("""
        {"info":{"access":{"level":4,"type":"Full Access","faction":true,"company":false},
        "user":{"id":\(42 + index),"faction_id":100,"company_id":null},
        "selections":{"user":[],"faction":[],"market":[],"property":[],"torn":[],
        "racing":[],"forum":[],"key":["info"],"company":[]}}}
        """.utf8)
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func waitForRequests(_ count: Int) async {
        while requests < count { await Task.yield() }
    }

    func finish(_ index: Int) { continuations.removeValue(forKey: index)?.resume() }
}

private actor SuspendedAccountFailureSession: NetworkSession {
    private var continuation: CheckedContinuation<Void, Never>?
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await withCheckedContinuation { continuation = $0 }
        throw URLError(.timedOut)
    }
    func waitForRequest() async { while continuation == nil { await Task.yield() } }
    func finish() { continuation?.resume(); continuation = nil }
}

/// Holds each request until the test completes it. A cancelled request can therefore
/// finish after its replacement started, reproducing issue #71 deterministically.
private final class ControlledHTTPErrorUserSnapshotService: UserSnapshotServicing, @unchecked Sendable {
    typealias LoadContinuation = CheckedContinuation<UserHTTPResponse, Error>

    private let lock = NSLock()
    private var loadIndex = 0
    private var continuations: [Int: LoadContinuation] = [:]
    var onLoad: (@Sendable (Int) -> Void)?

    func load(_ url: URL) async throws -> UserHTTPResponse {
        let index = lock.withLock {
            let index = loadIndex
            loadIndex += 1
            return index
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                continuations[index] = continuation
            }
            onLoad?(index)
        }
    }

    func complete(index: Int) {
        let continuation = lock.withLock { continuations.removeValue(forKey: index) }
        guard let continuation else {
            XCTFail("No pending load at index \(index)")
            return
        }
        continuation.resume(returning: UserHTTPResponse(data: Data(), statusCode: 503))
    }

    func fail(index: Int, error: Error) {
        let continuation = lock.withLock { continuations.removeValue(forKey: index) }
        guard let continuation else {
            XCTFail("No pending load at index \(index)")
            return
        }
        continuation.resume(throwing: error)
    }

    func drain() {
        let pending = lock.withLock {
            let pending = continuations.values
            continuations.removeAll()
            return Array(pending)
        }
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }

    func parseSnapshot(
        data: Data,
        requestedSelections: [String],
        grantedSelections: [String]?
    ) async -> TornServiceResult<UserSnapshotPayload> {
        .malformed(responseBytes: data.count)
    }
}

/// Simulates URLSession work that completes even after its caller is cancelled. This
/// proves account isolation does not rely on cooperative task cancellation.
private final class NonCooperativeDelayedNetworkSession: NetworkSession, @unchecked Sendable {
    private let responseData: Data
    private let delay: TimeInterval

    init(json: [String: Any], delay: TimeInterval) throws {
        self.responseData = try JSONSerialization.data(withJSONObject: json)
        self.delay = delay
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                let response = HTTPURLResponse(
                    url: request.url ?? URL(string: "https://api.torn.com")!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                continuation.resume(returning: (self.responseData, response))
            }
        }
    }
}

/// Returns a successful point-in-time poll while applying Torn code 14 only to the two
/// row-based fan-out endpoints. A code-14 envelope on `user.fast` is not representative:
/// that endpoint requests no row selections and now correctly stops fan-out on any main
/// error rather than issuing more requests into a limited API.
private final class DailyRowLimitNetworkSession: NetworkSession, @unchecked Sendable {
    private let userFastData: Data
    private let factionBasicData: Data
    private let userV2Data: Data
    private let rankedWarsData: Data
    private let dailyLimitData: Data

    init() throws {
        userFastData = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        factionBasicData = try TornAPIFixtures.toData([
            "name": "Test Faction",
            "ID": 123,
            "respect": 456,
            "chain": ["current": 0, "max": 0, "timeout": 0, "cooldown": 0]
        ])
        userV2Data = try TornAPIFixtures.toData(TornAPIFixtures.userV2Response())
        rankedWarsData = try TornAPIFixtures.toData(["rankedwars": []])
        dailyLimitData = try TornAPIFixtures.toData([
            "error": ["code": 14, "error": "Daily read limit reached"]
        ])
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let selections = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "selections" })?
            .value ?? ""

        let data: Data
        if url.path.contains("/v2/faction/news") {
            data = dailyLimitData
        } else if url.path.contains("/v2/faction/rankedwars") {
            data = rankedWarsData
        } else if url.path == "/v2/user" {
            data = userV2Data
        } else if url.pathComponents.contains("faction") {
            data = factionBasicData
        } else if selections.contains("events") {
            data = dailyLimitData
        } else {
            data = userFastData
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (data, response)
    }
}

/// Returns the correct successful schema for every endpoint in the poll fan-out.
/// A single generic user payload is intentionally insufficient now that each extracted
/// service owns strict semantic decoding for its endpoint.
private final class FanOutSuccessNetworkSession: NetworkSession, @unchecked Sendable {
    private let userData: Data
    private let factionBasicData: Data
    private let userV2Data: Data
    private let rankedWarsData: Data
    private let factionNewsData: Data

    init() throws {
        userData = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        factionBasicData = try TornAPIFixtures.toData([
            "name": "Test Faction",
            "ID": 123,
            "respect": 456,
            "chain": ["current": 0, "max": 0, "timeout": 0, "cooldown": 0],
        ])
        userV2Data = try TornAPIFixtures.toData(TornAPIFixtures.userV2Response())
        rankedWarsData = try TornAPIFixtures.toData(TornAPIFixtures.rankedWarsResponse())
        factionNewsData = try TornAPIFixtures.toData(TornAPIFixtures.factionNewsResponse)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let data: Data
        if url.path.contains("/v2/faction/news") {
            data = factionNewsData
        } else if url.path.contains("/v2/faction/rankedwars") {
            data = rankedWarsData
        } else if url.path == "/v2/user" {
            data = userV2Data
        } else if url.pathComponents.contains("faction") {
            data = factionBasicData
        } else {
            data = userData
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (data, response)
    }
}

// MARK: - Menu-bar accessibility (audit 2026-08-01, A-01)
//
// The menu-bar label is the only always-visible surface of this app. `MenuBarDisplay`
// used to carry presentation glyphs only (flag emoji, cooldown emoji), which left no
// name for VoiceOver to speak. These tests pin the spoken form of every case.

final class MenuBarAccessibilityTests: XCTestCase {

    func testSpokenDurationDropsEmptyLeadingComponents() {
        XCTAssertEqual(MenuBarDisplay.spokenDuration(0), "0 seconds")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(1), "less than 1 minute")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(45), "less than 1 minute")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(59), "less than 1 minute")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(60), "1 minute")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(155), "2 minutes")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(3599), "59 minutes")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(3600), "1 hour")
        XCTAssertEqual(MenuBarDisplay.spokenDuration(3840), "1 hour 4 minutes")
    }

    func testNegativeDurationDoesNotProduceNegativeSpeech() {
        XCTAssertEqual(MenuBarDisplay.spokenDuration(-30), "0 seconds")
    }

    func testEveryCaseSpeaksItsMeaningNotItsGlyph() {
        let cases: [MenuBarDisplay] = [
            .traveling(destination: "Japan", seconds: 155),
            .hospitalAbroad(destination: "Mexico", seconds: 600),
            .hospitalAtHome(seconds: 300),
            .jail(seconds: 90),
            .activeChain(current: 420, maximum: 500, seconds: 102),
            .cooldown(kind: .medical, seconds: 60),
            .nextEvent(category: .energy, seconds: 245),
            .fallbackIcon
        ]

        for display in cases {
            let spoken = display.accessibilityDescription
            XCTAssertFalse(spoken.isEmpty, "\(display) has no spoken form")
            // No case may fall back to reading out a bare glyph.
            for glyph in ["🇯🇵", "🇲🇽", "✈️", "🏥", "🚓", "💊", "🧪", "🩹"] {
                XCTAssertFalse(spoken.contains(glyph),
                               "\(display) leaks glyph \(glyph) into speech: \(spoken)")
            }
        }
    }

    func testSpokenFormsNameTheDestinationAndCooldownKind() {
        XCTAssertEqual(MenuBarDisplay.traveling(destination: "Japan", seconds: 155)
            .accessibilityDescription,
                       "Traveling to Japan, arriving in 2 minutes")
        XCTAssertEqual(MenuBarDisplay.hospitalAbroad(destination: "Mexico", seconds: 600)
            .accessibilityDescription,
                       "In hospital in Mexico, 10 minutes remaining")
        XCTAssertEqual(MenuBarDisplay.cooldown(kind: .drug, seconds: 60)
            .accessibilityDescription,
                       "Drug cooldown, 1 minute remaining")
        XCTAssertEqual(MenuBarDisplay.nextEvent(category: .energy, seconds: 245)
            .accessibilityDescription,
                       "Energy full in 4 minutes")
        // Consecutive seconds in the same minute bucket stay identical so VoiceOver stays quiet.
        XCTAssertEqual(MenuBarDisplay.traveling(destination: "Japan", seconds: 155).accessibilityDescription,
                       MenuBarDisplay.traveling(destination: "Japan", seconds: 154).accessibilityDescription)
    }

    func testUnknownDestinationStillSpeaksSomethingUseful() {
        let spoken = MenuBarDisplay.traveling(destination: nil, seconds: 30)
            .accessibilityDescription
        XCTAssertEqual(spoken, "Traveling, arriving in less than 1 minute")
        XCTAssertFalse(spoken.contains("Unknown"))
        XCTAssertFalse(spoken.contains("nil"))
    }
}

// MARK: - Browser open policy (audit 2026-08-01, S-01)
//
// `BrowserManager.open` used to fall through to `NSWorkspace.shared.open` for every
// non-http scheme, so a remotely-supplied string (GitHub release `html_url`) could
// reach an arbitrary registered URL handler. Only web URLs may leave this app.

final class BrowserManagerPolicyTests: XCTestCase {

    func testAcceptsOnlyWebURLs() {
        XCTAssertTrue(BrowserManager.isWebURL(URL(string: "https://www.torn.com/")!))
        XCTAssertTrue(BrowserManager.isWebURL(URL(string: "http://example.com/x?y=1")!))
        XCTAssertTrue(BrowserManager.isWebURL(URL(string: "HTTPS://WWW.TORN.COM/")!))
    }

    func testRejectsNonWebSchemes() {
        let hostile = [
            "file:///Applications/Calculator.app",
            "ssh://user@host",
            "ftp://example.com/x",
            "x-apple-helpbook://blah",
            "javascript:alert(1)",
            "mailto:someone@example.com",
            "custom-scheme://do-something"
        ]
        for raw in hostile {
            guard let url = URL(string: raw) else { continue }
            XCTAssertFalse(BrowserManager.isWebURL(url), "\(raw) must not be openable")
        }
    }

    func testRejectsWebSchemeWithoutHost() {
        XCTAssertFalse(BrowserManager.isWebURL(URL(string: "https://")!))
        XCTAssertFalse(BrowserManager.isWebURL(URL(string: "http:///path")!))
    }
}

// MARK: - Chain alert source of truth (audit 2026-08-01, C-01)
//
// The chain-expiring alert, the Next Action chain entry and the Status chain card all
// read `data?.chain` — the *user* snapshot. Torn's v1 `user` endpoint has no `chain`
// selection and `user.fast` never asked for one, so that field was permanently nil in
// production and all three surfaces were dead. The DEBUG UI fixture invented the key,
// which is why every test stayed green. These tests pin the real wiring.

@MainActor
final class ChainSourceTests: XCTestCase {

    private func makeAppState() -> AppState {
        AppState(session: MockNetworkSession(),
                 connectivity: ControllableConnectivity(connected: true),
                 defaults: .createMockDefaults())
    }

    func testLiveChainIsNilUntilFactionDataArrives() {
        let app = makeAppState()
        XCTAssertNil(app.liveChain, "no faction payload yet — nothing to report")
    }

    func testLiveChainMirrorsFactionPayload() throws {
        let app = makeAppState()
        let timeout = Int(Date().timeIntervalSince1970) + 30
        app.faction.basic = (
            FactionData(name: "Test", factionId: 1, respect: 10,
                        chain: FactionChain(current: 25, max: 100, timeout: timeout, cooldown: 0))
        )

        let chain = try XCTUnwrap(app.liveChain, "faction chain must surface as the live chain")
        XCTAssertEqual(chain.current, 25)
        XCTAssertEqual(chain.maximum, 100)
        XCTAssertEqual(chain.timeout, timeout, "timeout is an absolute Unix timestamp on both models")
        XCTAssertTrue(chain.isActive)
        XCTAssertGreaterThan(chain.timeoutRemaining(at: Date()), 0)
    }

    func testChainAlertFiresFromFactionDataInsideDangerWindow() {
        let app = makeAppState()
        let soon = Int(Date().timeIntervalSince1970) + 30   // < chainWarningThreshold (60)
        app.faction.basic = (
            FactionData(chain: FactionChain(current: 25, max: 100, timeout: soon, cooldown: 0))
        )

        XCTAssertTrue(app.chainExpiringShouldFire(app.liveChain),
                      "a chain sourced from faction data must arm the alert")
        XCTAssertFalse(app.chainExpiringShouldFire(app.liveChain),
                       "the persistent edge latch must collapse repeats on later polls")
    }

    func testChainAlertStaysSilentOutsideDangerWindow() {
        let app = makeAppState()
        let far = Int(Date().timeIntervalSince1970) + 600
        app.faction.basic = (
            FactionData(chain: FactionChain(current: 25, max: 100, timeout: far, cooldown: 0))
        )
        XCTAssertFalse(app.chainExpiringShouldFire(app.liveChain))
    }

    func testInactiveChainNeverFires() {
        let app = makeAppState()
        app.faction.basic = (
            FactionData(chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0))
        )
        let chain = app.liveChain
        XCTAssertEqual(chain?.isActive, false, "current == 0 is not an active chain")
        XCTAssertFalse(app.chainExpiringShouldFire(chain))
    }

    func testNextActionTimelineTakesChainFromFactionData() {
        let app = makeAppState()
        let timeout = Int(Date().timeIntervalSince1970) + 300
        app.faction.basic = (
            FactionData(chain: FactionChain(current: 25, max: 100, timeout: timeout, cooldown: 0))
        )
        let snapshot = app.makeNextActionSnapshot()
        XCTAssertEqual(snapshot.chainTimeoutAt, timeout,
                       "the Next Action timeline must see the faction-sourced chain")
    }
}

// MARK: - Scheduled travel alerts are account-scoped (audit F-01)

@MainActor
final class TravelNotificationAccountScopeTests: XCTestCase {
    private func makeApp() -> (AppState, () -> Int) {
        let notifier = RecordingNotifier()
        let app = AppState(session: MockNetworkSession(),
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults(),
                           notifier: notifier)
        return (app, { notifier.cancelled.count })
    }

    /// A "Landing Soon!" alert scheduled for account A must not fire after the user
    /// switched to account B — B is not travelling.
    func testChangingTheKeyCancelsScheduledTravelNotifications() {
        let (app, cancels) = makeApp()
        app.apiKey = "account_a"
        let before = cancels()

        app.apiKey = "account_b"

        XCTAssertGreaterThan(cancels(), before)
    }

    func testRemovingOrReplacingTheKeyForgetsNetworthBaselines() {
        let defaults = UserDefaults.createMockDefaults()
        let app = AppState(session: MockNetworkSession(),
                           connectivity: ControllableConnectivity(),
                           defaults: defaults,
                           notifier: RecordingNotifier())
        for nextKey in ["account_b", ""] {
            app.apiKey = "account_a"
            NetworthBaselineStore.resolveBaseline(playerID: 1, currentTotal: 100, at: Date(), defaults: defaults)
            XCTAssertNotNil(NetworthBaselineStore.loadBaseline(playerID: 1, defaults: defaults))

            app.apiKey = nextKey

            XCTAssertNil(NetworthBaselineStore.loadBaseline(playerID: 1, defaults: defaults))
        }
    }

    func testClearingTheKeyCancelsScheduledTravelNotifications() {
        let (app, cancels) = makeApp()
        app.apiKey = "account_a"
        let before = cancels()

        app.apiKey = ""

        XCTAssertGreaterThan(cancels(), before)
    }

    func testPermanentKeyErrorCancelsScheduledTravelNotifications() {
        let (app, cancels) = makeApp()
        app.apiKey = "account_a"
        let before = cancels()

        app.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))

        XCTAssertGreaterThan(cancels(), before)
    }
}

// MARK: - Cadence changes take effect without a relaunch (audit F-03)

@MainActor
final class PollingCadenceChangeTests: XCTestCase {
    private func makeApp() -> AppState {
        let app = AppState(session: MockNetworkSession(),
                           connectivity: ControllableConnectivity(),
                           defaults: .createMockDefaults())
        app.apiKey = "cadence-\(UUID().uuidString)"
        return app
    }

    /// Settings sets `refreshInterval` and then calls `startPolling()`, which returns early
    /// while a timer is running and the last poll is recent — so the old cadence stuck.
    func testChangingRefreshIntervalReinstallsTheRunningPollTimer() {
        let app = makeApp()
        app.refreshInterval = 30
        app.startPolling()
        XCTAssertEqual(app.pollTimer.interval, 30)

        app.refreshInterval = 60
        app.startPolling()

        XCTAssertEqual(app.pollTimer.interval, 60)
        app.stopPolling()
    }

    func testChangingRefreshIntervalWhileStoppedDoesNotStartPolling() {
        let app = makeApp()
        app.refreshInterval = 60
        XCTAssertFalse(app.pollTimer.isRunning)
        XCTAssertNil(app.pollTimer.interval)
    }

    func testChangingForumIntervalReinstallsTheRunningForumTimer() {
        let app = makeApp()
        app.forumWatch.config.pollingIntervalSeconds = 180
        app.startForumPolling()
        XCTAssertEqual(app.forumTimer.interval, 180)
        // A forum poll just landed — the state in which `startForumPolling` returns early.
        app.lastForumFetchAt = Date()

        app.forumWatch.config.pollingIntervalSeconds = 300
        app.startForumPolling()

        XCTAssertEqual(app.forumTimer.interval, 300)
        app.stopForumPolling()
    }
}

// MARK: - Unified Alerts Settings, Gating, Thresholds, and Sound

@MainActor
final class UnifiedAlertPreferencesTests: XCTestCase {
    private func makeApp(
        defaults: UserDefaults = .createMockDefaults(),
        clock: TimeSource = MutableTimeSource(),
        notifier: RecordingNotifier = RecordingNotifier()
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        return (app, notifier, defaults)
    }

    private func makeSnapshot(
        energy: Bar = Bar(current: 50, maximum: 100),
        nerve: Bar = Bar(current: 50, maximum: 100),
        life: Bar = Bar(current: 100, maximum: 100),
        happy: Bar = Bar(current: 50, maximum: 100),
        cooldowns: Cooldowns = Cooldowns(drug: 100, medical: 100, booster: 100),
        travel: Travel = Travel(destination: "Torn", timestamp: 0, departed: 0, timeLeft: 0),
        status: Status = Status(description: "Okay", details: nil, state: "Okay", until: 0)
    ) -> TornResponse {
        TornResponse(
            name: "Tester",
            playerId: 1,
            energy: energy,
            nerve: nerve,
            life: life,
            happy: happy,
            cooldowns: cooldowns,
            travel: travel,
            status: status,
            events: nil,
            serverTimestamp: nil,
            legacyTimestamp: nil
        )
    }

    // MARK: - AlertPreferences tolerant decoding & persistence

    func testAlertPreferencesTolerantDecodingFallsBackToDefaults() throws {
        let empty = Data("{}".utf8)
        let decodedEmpty = try JSONDecoder().decode(AlertPreferences.self, from: empty)
        XCTAssertEqual(decodedEmpty, AlertPreferences())

        let partial = Data("""
        {
            "masterEnabled": false,
            "sound": "UnknownFutureSound",
            "medicalReadyEnabled": false
        }
        """.utf8)
        let decodedPartial = try JSONDecoder().decode(AlertPreferences.self, from: partial)
        XCTAssertFalse(decodedPartial.masterEnabled)
        XCTAssertEqual(decodedPartial.sound, .default, "unknown sound raw value must fall back to .default")
        XCTAssertTrue(decodedPartial.drugReadyEnabled)
        XCTAssertFalse(decodedPartial.medicalReadyEnabled)
        XCTAssertTrue(decodedPartial.boosterReadyEnabled)
        XCTAssertTrue(decodedPartial.releasedEnabled)
        XCTAssertTrue(decodedPartial.landedEnabled)
        XCTAssertTrue(decodedPartial.chainExpiringEnabled)
    }

    func testAlertPreferencesRoundTripAndPersistenceAcrossRelaunch() async {
        let store = UserDefaults.createMockDefaults()
        let (firstLaunch, _, _) = makeApp(defaults: store)
        firstLaunch.alertPreferences.masterEnabled = false
        firstLaunch.alertPreferences.sound = .glass
        firstLaunch.alertPreferences.drugReadyEnabled = false
        firstLaunch.alertPreferences.boosterReadyEnabled = false
        firstLaunch.alertPreferences.chainExpiringEnabled = false

        let (secondLaunch, _, _) = makeApp(defaults: store)
        await secondLaunch.waitForHydration()
        XCTAssertEqual(secondLaunch.alertPreferences, firstLaunch.alertPreferences)
        XCTAssertFalse(secondLaunch.alertPreferences.masterEnabled)
        XCTAssertEqual(secondLaunch.alertPreferences.sound, .glass)
        XCTAssertFalse(secondLaunch.alertPreferences.drugReadyEnabled)
        XCTAssertTrue(secondLaunch.alertPreferences.medicalReadyEnabled)
        XCTAssertFalse(secondLaunch.alertPreferences.boosterReadyEnabled)
        XCTAssertTrue(secondLaunch.alertPreferences.releasedEnabled)
        XCTAssertTrue(secondLaunch.alertPreferences.landedEnabled)
        XCTAssertFalse(secondLaunch.alertPreferences.chainExpiringEnabled)
    }

    // MARK: - Per-alert toggles (OC, virus, bounty)

    func testMissingOCVirusBountyKeysDecodeToEnabled() throws {
        let legacy = Data(#"{"masterEnabled":true,"drugReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertTrue(decoded.ocReadyEnabled)
        XCTAssertTrue(decoded.virusReadyEnabled)
        XCTAssertTrue(decoded.bountyOnMeEnabled)
        XCTAssertTrue(decoded.cityBankReadyEnabled)
        XCTAssertTrue(decoded.foreignStockRestockEnabled)
        XCTAssertTrue(decoded.newMessagesEnabled)
        XCTAssertTrue(decoded.newEventsEnabled)
        XCTAssertTrue(decoded.menuBarUnreadBadgeEnabled)
        XCTAssertFalse(decoded.drugReadyEnabled)
    }

    func testEachOCVirusBountyToggleSuppressesOnlyItsAlert() {
        let cases: [(WritableKeyPath<AlertPreferences, Bool>, NotificationType)] = [
            (\.ocReadyEnabled, .ocReady),
            (\.virusReadyEnabled, .virusReady),
            (\.bountyOnMeEnabled, .bountyOnMe),
            (\.cityBankReadyEnabled, .cityBankReady),
            (\.foreignStockRestockEnabled, .foreignStockRestock),
            (\.newMessagesEnabled, .newMessage),
            (\.newEventsEnabled, .newEvent)
        ]
        for (off, offType) in cases {
            let (app, notifier, _) = makeApp()
            app.alertPreferences[keyPath: off] = false
            for (_, type) in cases { app.sendAlert(title: "t", body: "b", type: type) }
            app.sendAlert(title: "t", body: "b", type: .drugReady)
            let sent = notifier.sent.map(\.type)
            XCTAssertFalse(sent.contains(offType), "\(offType) should be suppressed")
            XCTAssertEqual(sent.count, cases.count, "other alerts must still fire for \(offType)")
        }
    }

    func testAlertPreferencesBackwardCompatibleDecodeAndPersistenceForOCAlerts() async throws {
        let legacy = Data(#"{"masterEnabled":true,"ocReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertFalse(decoded.ocReadyEnabled)
        XCTAssertTrue(decoded.ocMissingItemEnabled)
        XCTAssertFalse(decoded.ocIdleEnabled)

        let store = UserDefaults.createMockDefaults()
        let (firstLaunch, _, _) = makeApp(defaults: store)
        firstLaunch.alertPreferences.ocMissingItemEnabled = false
        firstLaunch.alertPreferences.ocIdleEnabled = true

        let (secondLaunch, _, _) = makeApp(defaults: store)
        await secondLaunch.waitForHydration()
        XCTAssertFalse(secondLaunch.alertPreferences.ocMissingItemEnabled)
        XCTAssertTrue(secondLaunch.alertPreferences.ocIdleEnabled)
    }

    func testOCAlertTogglesGateNotificationsIndependently() {
        let (app, notifier, _) = makeApp()

        app.alertPreferences.ocMissingItemEnabled = false
        app.alertPreferences.ocIdleEnabled = false
        app.sendAlert(title: "Missing OC item", body: "Need Lockpick", type: .ocMissingItem)
        app.sendAlert(title: "No OC joined", body: "Join an OC", type: .ocIdle)
        XCTAssertTrue(notifier.sent.isEmpty)

        app.alertPreferences.ocMissingItemEnabled = true
        app.sendAlert(title: "Missing OC item", body: "Need Lockpick", type: .ocMissingItem)
        XCTAssertEqual(notifier.sent.map(\.type), [.ocMissingItem])

        app.alertPreferences.ocIdleEnabled = true
        app.sendAlert(title: "No OC joined", body: "Join an OC", type: .ocIdle)
        XCTAssertEqual(notifier.sent.map(\.type), [.ocMissingItem, .ocIdle])
    }

    func testApplyUserV2PayloadEmitsOCMissingItemOncePerCrimeAndItem() {
        let (app, notifier, _) = makeApp()
        app.player.data = makeSnapshot()
        app.referenceCatalog.itemCatalog = [206: "Lockpick"]

        func ocPayload(_ oc: OrganizedCrime2?) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: .replace(oc),
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        let crimeWithMissing = OrganizedCrime2(
            id: 501,
            name: "Blast from the Past",
            status: "Planning",
            slots: [
                OCSlot(
                    position: "Picklock",
                    user: OCSlotUser(id: 1, progress: 68),
                    itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: false)
                )
            ]
        )

        app.applyUserV2Payload(ocPayload(nil))
        app.applyUserV2Payload(ocPayload(crimeWithMissing))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .ocMissingItem)
        XCTAssertEqual(notifier.sent.first?.title, "Missing OC item")
        XCTAssertEqual(
            notifier.sent.first?.body,
            "Lockpick (Consumed) is needed for Blast from the Past. Click to open Item Market."
        )
        XCTAssertEqual(notifier.sent.first?.url, TornLink.itemMarket(itemID: 206))

        // Repeated poll for same crime and item must not duplicate.
        app.applyUserV2Payload(ocPayload(crimeWithMissing))
        XCTAssertEqual(notifier.sent.count, 1)

        // New crime with unknown catalog item falls back to Item #<id> and Reusable label.
        let secondCrime = OrganizedCrime2(
            id: 502,
            name: "Break the Bank",
            status: "Planning",
            slots: [
                OCSlot(
                    position: "Hacker",
                    user: OCSlotUser(id: 1, progress: 20),
                    itemRequirement: OCItemRequirement(id: 999, isReusable: true, isAvailable: false)
                )
            ]
        )
        app.applyUserV2Payload(ocPayload(secondCrime))
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(
            notifier.sent.last?.body,
            "Item #999 (Reusable) is needed for Break the Bank. Click to open Item Market."
        )
        XCTAssertEqual(notifier.sent.last?.url, TornLink.itemMarket(itemID: 999))
    }

    func testOCMissingItemAlreadyMissingAtFirstSightIsSeededSilently() {
        let (app, notifier, _) = makeApp()
        app.player.data = makeSnapshot()

        func crime(_ id: Int) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: .replace(OrganizedCrime2(
                    id: id,
                    name: "Vault",
                    status: "Planning",
                    slots: [
                        OCSlot(
                            position: "Picklock",
                            user: OCSlotUser(id: 1, progress: 10),
                            itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: false)
                        )
                    ]
                )),
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        app.applyUserV2Payload(crime(501))
        app.applyUserV2Payload(crime(501))
        XCTAssertTrue(notifier.sent.isEmpty)

        app.applyUserV2Payload(crime(502))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocMissingItem])
    }

    func testOCMissingItemReAlertsAfterItemRecoveryForSameCrimeAndItem() {
        let (app, notifier, _) = makeApp()
        app.player.data = makeSnapshot()
        app.referenceCatalog.itemCatalog = [206: "Lockpick"]

        func ocPayload(isAvailable: Bool) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: .replace(OrganizedCrime2(
                    id: 501,
                    name: "Blast from the Past",
                    status: "Planning",
                    slots: [
                        OCSlot(
                            position: "Picklock",
                            user: OCSlotUser(id: 1, progress: 68),
                            itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: isAvailable)
                        )
                    ]
                )),
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        // Seed initial state with item available, then lose it -> first alert fires.
        app.applyUserV2Payload(ocPayload(isAvailable: true))
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocMissingItem])

        // Repeated poll while still missing does not duplicate.
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(notifier.sent.count, 1)

        // Acquiring the item records the "none" recovery epoch without alerting.
        app.applyUserV2Payload(ocPayload(isAvailable: true))
        XCTAssertEqual(notifier.sent.count, 1)

        // Losing the same item again for the same crime re-alerts once.
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocMissingItem, .ocMissingItem])
        XCTAssertEqual(notifier.sent.last?.url, TornLink.itemMarket(itemID: 206))

        // Staying missing after re-alert stays suppressed.
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(notifier.sent.count, 2)
    }

    func testOCMissingItemRecoveryEpochPersistsAcrossRestart() {
        let store = UserDefaults.createMockDefaults()

        func ocPayload(isAvailable: Bool) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: .replace(OrganizedCrime2(
                    id: 501,
                    name: "Blast from the Past",
                    status: "Planning",
                    slots: [
                        OCSlot(
                            position: "Picklock",
                            user: OCSlotUser(id: 1, progress: 68),
                            itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: isAvailable)
                        )
                    ]
                )),
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        let (firstLaunch, firstNotifier, _) = makeApp(defaults: store)
        firstLaunch.player.data = makeSnapshot()
        firstLaunch.referenceCatalog.itemCatalog = [206: "Lockpick"]

        firstLaunch.applyUserV2Payload(ocPayload(isAvailable: true))
        firstLaunch.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(firstNotifier.sent.map(\.type), [.ocMissingItem])

        // Recovering the item persists "none" to shared UserDefaults.
        firstLaunch.applyUserV2Payload(ocPayload(isAvailable: true))
        XCTAssertEqual(firstNotifier.sent.count, 1)

        // After restart, losing the same item in the same crime must re-alert.
        let (secondLaunch, secondNotifier, _) = makeApp(defaults: store)
        secondLaunch.player.data = makeSnapshot()
        secondLaunch.referenceCatalog.itemCatalog = [206: "Lockpick"]

        secondLaunch.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(secondNotifier.sent.map(\.type), [.ocMissingItem])
        XCTAssertEqual(
            secondNotifier.sent.first?.body,
            "Lockpick (Consumed) is needed for Blast from the Past. Click to open Item Market."
        )
        XCTAssertEqual(secondNotifier.sent.first?.url, TornLink.itemMarket(itemID: 206))

        // Repeated poll after relaunch stays suppressed.
        secondLaunch.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertEqual(secondNotifier.sent.count, 1)
    }

    func testEffectivePlayerId_prefersHydratedProfileAndFallsBackToKeyInfo() {
        let (app, _, _) = makeApp()
        XCTAssertNil(app.effectivePlayerId)

        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: true),
            user: .init(id: 777, factionId: 10),
            selections: .init(user: ["basic"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        XCTAssertEqual(app.effectivePlayerId, 777, "must fall back to keyInfo user.id before profile hydration")

        app.player.data = makeSnapshot() // playerId == 1
        XCTAssertEqual(app.effectivePlayerId, 1, "hydrated player.data.playerId must take precedence")
    }

    func testStatusViewMissingOCItemAlert_resolvesWithKeyInfoFallbackAfterReadyAtAndWhenOCHidden() throws {
        let (app, _, _) = makeApp()
        app.referenceCatalog.itemCatalog = [206: "Lockpick"]
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: true),
            user: .init(id: 777, factionId: 10),
            selections: .init(user: ["organizedcrime"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        // Profile not hydrated yet (player.data == nil), readyAt already in the past, and .organizedCrime hidden.
        app.player.data = nil
        app.hiddenNextActionCategories.insert(.organizedCrime)
        app.player.organizedCrime = OrganizedCrime2(
            id: 501,
            name: "Blast from the Past",
            status: "Planning",
            readyAt: 1_000,
            slots: [
                OCSlot(
                    position: "Picklock",
                    user: OCSlotUser(id: 777, progress: 100),
                    itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: false)
                )
            ]
        )

        XCTAssertTrue(app.hasMissingOCItem)
        let alert = try XCTUnwrap(StatusView.missingOCItemAlert(
            for: app.player.organizedCrime,
            playerId: app.effectivePlayerId,
            itemName: { app.itemName(for: $0) }
        ))
        XCTAssertEqual(alert.itemID, 206)
        XCTAssertEqual(alert.itemName, "Lockpick")
        XCTAssertEqual(alert.detail, "Lockpick (Consumed) required for Blast from the Past (Picklock)")
    }

    func testOC2StatusView_overridesReadyWithMissingItemAlertAndSpokenStatus() {
        let oc = OrganizedCrime2(
            id: 501,
            name: "Blast from the Past",
            status: "Planning",
            readyAt: 1_000,
            slots: [
                OCSlot(
                    position: "Picklock",
                    user: OCSlotUser(id: 777, progress: 100),
                    itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: false)
                )
            ]
        )
        let view = OC2StatusView(oc: oc, playerId: 777, itemName: { $0 == 206 ? "Lockpick" : "Item #\($0)" })

        // When remaining == 0 and an item is missing, override .ready/"Ready" with .alert/"Missing item".
        let blockedRow = view.topRowPresentation(remaining: 0, hasMissingItem: true)
        XCTAssertEqual(blockedRow.tone, .alert)
        XCTAssertEqual(blockedRow.value, "Missing item")
        let blockedSpoken = view.spokenStatus(remaining: 0, detail: "Planning, 1/1 filled", hasMissingItem: true)
        XCTAssertEqual(blockedSpoken, "Blast from the Past, Planning, 1/1 filled, Missing item")
        XCTAssertFalse(blockedSpoken.contains("Ready"))

        // When remaining == 0 and no item is missing, preserve .ready/"Ready".
        let readyRow = view.topRowPresentation(remaining: 0, hasMissingItem: false)
        XCTAssertEqual(readyRow.tone, .ready)
        XCTAssertEqual(readyRow.value, "Ready")
        XCTAssertEqual(
            view.spokenStatus(remaining: 0, detail: "Planning, 1/1 filled", hasMissingItem: false),
            "Blast from the Past, Planning, 1/1 filled, Ready"
        )

        // While still counting down, keep .counting tone and countdown value.
        let countingRow = view.topRowPresentation(remaining: 120, hasMissingItem: true)
        XCTAssertEqual(countingRow.tone, .counting)
        XCTAssertEqual(countingRow.value, TornFormatter.clock(120))
    }

    func testOCReadyNotification_suppressedWhileItemMissingAndFiresOnceWhenAvailable() {
        let now = 1_780_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(now)))
        let (app, notifier, _) = makeApp(clock: clock)
        // Use keyInfo fallback (player.data == nil) to verify effectivePlayerId is used.
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: true),
            user: .init(id: 777, factionId: 10),
            selections: .init(user: ["organizedcrime"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        app.player.data = nil
        app.referenceCatalog.itemCatalog = [206: "Lockpick"]

        func ocPayload(isAvailable: Bool) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: .replace(OrganizedCrime2(
                    id: 601,
                    name: "Blast from the Past",
                    status: "Planning",
                    readyAt: now - 60,
                    slots: [
                        OCSlot(
                            position: "Picklock",
                            user: OCSlotUser(id: 777, progress: 100),
                            itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: isAvailable)
                        )
                    ]
                )),
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        // Poll past-ready crime with missing item -> no .ocReady (and ready epoch is not consumed).
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertFalse(notifier.sent.contains { $0.type == .ocReady })

        // Repeated poll while still missing -> still no .ocReady.
        app.applyUserV2Payload(ocPayload(isAvailable: false))
        XCTAssertFalse(notifier.sent.contains { $0.type == .ocReady })

        // Poll same crime ID after item requirement becomes available -> exactly one .ocReady.
        app.applyUserV2Payload(ocPayload(isAvailable: true))
        XCTAssertEqual(notifier.sent.filter { $0.type == .ocReady }.count, 1)

        // Repeated poll after item is available -> no duplicate .ocReady.
        app.applyUserV2Payload(ocPayload(isAvailable: true))
        XCTAssertEqual(notifier.sent.filter { $0.type == .ocReady }.count, 1)
    }

    func testOrganizedCrimeIsAnsweredOnlyAfterTornReturnsTheSection() {
        let (app, _, _) = makeApp()

        func payload(_ section: OrganizedCrimeSection) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: section,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        XCTAssertFalse(app.player.organizedCrimeAnswered)
        app.applyUserV2Payload(payload(.unchanged))
        XCTAssertFalse(app.player.organizedCrimeAnswered)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertTrue(app.player.organizedCrimeAnswered)
        app.applyUserV2Payload(payload(.unavailable(message: "Faction not migrated")))
        XCTAssertFalse(app.player.organizedCrimeAnswered)
    }

    func testApplyUserV2PayloadEmitsOCIdleOnlyOnActiveToNilTransitionForFactionMember() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.ocIdleEnabled = true
        app.faction.basic = FactionData(
            name: "Nightfall Syndicate",
            factionId: 41820,
            respect: 1_482_910,
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0)
        )

        func payload(_ section: OrganizedCrimeSection) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: section,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        let activeOC = OrganizedCrime2(id: 700, name: "Vault", status: "Planning")

        // First sight active -> seeds cleared state, no alert.
        app.applyUserV2Payload(payload(.replace(activeOC)))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Active -> nil transitions to idle -> emits .ocIdle once.
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocIdle])
        XCTAssertEqual(notifier.sent.first?.url, TornLink.factionCrimes)

        // Staying nil does not re-alert.
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocIdle])

        // Rejoining then hitting error code 27 (.unavailable) must NOT emit .ocIdle.
        app.applyUserV2Payload(payload(.replace(activeOC)))
        clock.advance(60)
        app.applyUserV2Payload(payload(.unavailable(message: "Faction not migrated")))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocIdle])
        XCTAssertEqual(app.player.organizedCrimeUnavailableReason, "Faction not migrated")
    }

    func testApplyUserV2PayloadSeedsOCIdleOnFirstSightAndSuppressesWithoutFaction() {
        // First sight already nil with faction present must seed silently (no launch burst).
        let (seededApp, seededNotifier, _) = makeApp()
        seededApp.alertPreferences.ocIdleEnabled = true
        seededApp.faction.basic = FactionData(
            name: "Nightfall Syndicate",
            factionId: 41820,
            respect: 1_482_910,
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0)
        )
        let nilPayload = UserV2Payload(
            organizedCrime: .replace(nil),
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )
        seededApp.applyUserV2Payload(nilPayload)
        XCTAssertTrue(seededNotifier.sent.isEmpty, "first sight nil must seed silently")

        // Without factionData, active -> nil must not emit .ocIdle.
        let (soloApp, soloNotifier, _) = makeApp()
        soloApp.alertPreferences.ocIdleEnabled = true
        let activePayload = UserV2Payload(
            organizedCrime: .replace(OrganizedCrime2(id: 701, name: "Vault", status: "Planning")),
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )
        soloApp.applyUserV2Payload(activePayload)
        soloApp.applyUserV2Payload(nilPayload)
        XCTAssertTrue(soloNotifier.sent.isEmpty, "players without factionData must not get .ocIdle alerts")
    }

    func testIsInFactionUsesKeyInfoWithFactionDataFallback() {
        let (app, _, _) = makeApp()
        let sampleFaction = FactionData(
            name: "Nightfall Syndicate",
            factionId: 41820,
            respect: 1_482_910,
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0)
        )

        // Neither keyInfo nor factionData -> false.
        XCTAssertFalse(app.isInFaction)

        // Fallback to factionData when keyInfo is nil.
        app.faction.basic = sampleFaction
        XCTAssertTrue(app.isInFaction)

        // When keyInfo is present with factionId == nil, it takes precedence over stale factionData.
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(
                user: ["organizedcrime"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertFalse(app.isInFaction)

        // Minimal Access key with factionId != nil and factionData == nil -> true.
        app.faction.basic = nil
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false),
            user: .init(id: 42, factionId: 41820),
            selections: .init(
                user: ["organizedcrime"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertTrue(app.isInFaction)
    }

    func testApplyUserV2PayloadEmitsOCIdleForMinimalAccessKeyWithoutFactionData() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.ocIdleEnabled = true
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false),
            user: .init(id: 42, factionId: 41820),
            selections: .init(
                user: ["organizedcrime"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertNil(app.factionData)
        XCTAssertTrue(app.isInFaction)

        func payload(_ section: OrganizedCrimeSection) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: section,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        let activeOC = OrganizedCrime2(id: 702, name: "Vault", status: "Planning")

        // First sight active -> seeds cleared state without alerting.
        app.applyUserV2Payload(payload(.replace(activeOC)))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Active -> nil emits .ocIdle even though factionData remains nil on Minimal Access key.
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocIdle])
        XCTAssertEqual(notifier.sent.first?.url, TornLink.factionCrimes)
        XCTAssertTrue(app.player.organizedCrimeAnswered)
    }

    func testApplyUserV2PayloadSuppressesOCIdleForSoloPlayerWithKeyInfo() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.ocIdleEnabled = true
        // Even if stale factionData is still cached, keyInfo with factionId == nil suppresses .ocIdle.
        app.faction.basic = FactionData(
            name: "Former Faction",
            factionId: 41820,
            respect: 1_000,
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0)
        )
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(
                user: ["organizedcrime"], faction: ["basic"], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertFalse(app.isInFaction)

        func payload(_ section: OrganizedCrimeSection) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: section,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        app.applyUserV2Payload(payload(.replace(OrganizedCrime2(id: 703, name: "Vault", status: "Planning"))))
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertTrue(notifier.sent.isEmpty, "solo players with user.factionId == nil must not receive .ocIdle alerts")
    }

    func testApplyUserV2PayloadSeedsAndAlertsOCIdleBeforeFactionBasicPopulates() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.ocIdleEnabled = true
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: true),
            user: .init(id: 42, factionId: 41820),
            selections: .init(
                user: ["organizedcrime"], faction: ["basic"], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )

        func payload(_ section: OrganizedCrimeSection) -> UserV2Payload {
            UserV2Payload(
                organizedCrime: section,
                refills: .unchanged,
                education: .unchanged,
                bounties: .unchanged,
                bountiesTimestamp: nil,
                bountiesDelay: nil,
                notifications: .unchanged,
                malformedSelections: []
            )
        }

        // Cold launch: user.v2 finishes before faction.basic populates factionData.
        XCTAssertNil(app.factionData)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertTrue(notifier.sent.isEmpty, "first sight nil before faction.basic loads must seed silently")

        // When faction.basic arrives later and another nil poll occurs, it must still not burst.
        app.faction.basic = FactionData(
            name: "Nightfall Syndicate",
            factionId: 41820,
            respect: 1_482_910,
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 0)
        )
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertTrue(notifier.sent.isEmpty, "already-seeded idle state must not emit after factionData arrives")

        // Active -> nil after cold-launch seeding emits .ocIdle once.
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(OrganizedCrime2(id: 704, name: "Vault", status: "Planning"))))
        clock.advance(60)
        app.applyUserV2Payload(payload(.replace(nil)))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocIdle])
    }

    func testCityBankReadyNotificationFiresOnceAndRespectsToggles() {
        XCTAssertEqual(NotificationType.cityBankReady.url, TornLink.bank)

        let (app, notifier, _) = makeApp()
        let emptySnapshot = makeSnapshot()
        let active = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 388_800)
        let matured = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 0)

        // Seed active investment, then mature -> fires once with bank.php type.
        app.checkNotifications(newData: emptySnapshot, money: active)
        XCTAssertTrue(notifier.sent.isEmpty)

        app.checkNotifications(newData: emptySnapshot, money: matured)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .cityBankReady)
        XCTAssertEqual(notifier.sent.first?.title, "City Bank Ready!")
        XCTAssertEqual(notifier.sent.first?.body, "$2,000,000,000 investment matured. Click to open Bank.")

        // Repeated poll while matured does not duplicate.
        app.checkNotifications(newData: emptySnapshot, money: matured)
        XCTAssertEqual(notifier.sent.count, 1)

        // Respects cityBankReadyEnabled = false on a fresh edge.
        app.alertPreferences.cityBankReadyEnabled = false
        app.checkNotifications(newData: emptySnapshot, money: active)
        app.checkNotifications(newData: emptySnapshot, money: matured)
        XCTAssertEqual(notifier.sent.count, 1)

        // Respects masterEnabled = false on a fresh edge.
        app.alertPreferences.cityBankReadyEnabled = true
        app.alertPreferences.masterEnabled = false
        app.checkNotifications(newData: emptySnapshot, money: active)
        app.checkNotifications(newData: emptySnapshot, money: matured)
        XCTAssertEqual(notifier.sent.count, 1)
    }

    // MARK: - Master mute gating

    func testMasterToggleMutesAllAlertsWhilePreservingChildToggles() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)

        // Seed latches in non-triggered state.
        let initial = makeSnapshot(
            energy: Bar(current: 50, maximum: 100),
            cooldowns: Cooldowns(drug: 300, medical: 300, booster: 300),
            travel: Travel(destination: "Japan", timestamp: 1_700_000_600, departed: 1_700_000_000, timeLeft: 600),
            status: Status(description: "In hospital", details: nil, state: "Hospital", until: 1_700_000_100)
        )
        app.checkNotifications(newData: initial)
        app.player.previousTravel = initial.travel
        XCTAssertTrue(notifier.sent.isEmpty)

        // Switch off master alerts; child toggles must stay intact.
        app.alertPreferences.masterEnabled = false
        XCTAssertTrue(app.alertPreferences.drugReadyEnabled)
        XCTAssertTrue(app.alertPreferences.medicalReadyEnabled)
        XCTAssertTrue(app.alertPreferences.boosterReadyEnabled)
        XCTAssertTrue(app.alertPreferences.releasedEnabled)
        XCTAssertTrue(app.alertPreferences.landedEnabled)
        XCTAssertTrue(app.alertPreferences.chainExpiringEnabled)

        // Trigger bar, cooldowns, landing, release, and chain expiring while muted.
        let triggered = makeSnapshot(
            energy: Bar(current: 100, maximum: 100),
            cooldowns: Cooldowns(drug: 0, medical: 0, booster: 0),
            travel: Travel(destination: "Japan", timestamp: 0, departed: 0, timeLeft: 0),
            status: Status(description: "Okay", details: nil, state: "Okay", until: 0)
        )
        app.checkNotifications(newData: triggered)

        app.faction.basic = FactionData(
            name: "Test",
            factionId: 1,
            respect: 100,
            chain: FactionChain(current: 10, max: 100, timeout: 1_700_000_030, cooldown: 0)
        )
        app.checkChainNotification()

        XCTAssertTrue(notifier.sent.isEmpty, "master toggle off must block bar, cooldown, release, landing, and chain alerts")
    }

    // MARK: - Individual alert gating

    func testIndividualCooldownReleaseLandingAndChainTogglesGateDelivery() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)

        // Disable Medical, Booster, Released, and Chain; leave Drug and Landed enabled.
        app.alertPreferences.medicalReadyEnabled = false
        app.alertPreferences.boosterReadyEnabled = false
        app.alertPreferences.releasedEnabled = false
        app.alertPreferences.chainExpiringEnabled = false

        let seed = makeSnapshot(
            cooldowns: Cooldowns(drug: 300, medical: 300, booster: 300),
            travel: Travel(destination: "UK", timestamp: 1_700_000_600, departed: 1_700_000_000, timeLeft: 600),
            status: Status(description: "In jail", details: nil, state: "Jail", until: 1_700_000_100)
        )
        app.checkNotifications(newData: seed)
        app.player.previousTravel = seed.travel

        let triggered = makeSnapshot(
            cooldowns: Cooldowns(drug: 0, medical: 0, booster: 0),
            travel: Travel(destination: "UK", timestamp: 0, departed: 0, timeLeft: 0),
            status: Status(description: "Okay", details: nil, state: "Okay", until: 0)
        )
        app.checkNotifications(newData: triggered)

        app.faction.basic = FactionData(
            name: "Test",
            factionId: 1,
            respect: 100,
            chain: FactionChain(current: 10, max: 100, timeout: 1_700_000_030, cooldown: 0)
        )
        app.checkChainNotification()

        XCTAssertEqual(notifier.sent.map(\.type), [.drugReady, .landed])
    }

    // MARK: - life_low falling threshold & bar rule persistence

    func testLifeLowRuleFiresOnFallingThresholdAndRearmsAbove() {
        let (app, notifier, _) = makeApp()
        app.updateNotificationRule(id: "life_low", enabled: true, threshold: 25)

        // Seed above threshold: no alert.
        app.checkNotifications(newData: makeSnapshot(life: Bar(current: 80, maximum: 100)))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Drop to exact threshold (25%): fires once.
        app.checkNotifications(newData: makeSnapshot(life: Bar(current: 25, maximum: 100)))
        XCTAssertEqual(notifier.sent.map(\.type), [.life])

        // Stay low (10%): does not repeat.
        app.checkNotifications(newData: makeSnapshot(life: Bar(current: 10, maximum: 100)))
        XCTAssertEqual(notifier.sent.count, 1)

        // Recover above threshold (26%): re-arms silently.
        app.checkNotifications(newData: makeSnapshot(life: Bar(current: 26, maximum: 100)))
        XCTAssertEqual(notifier.sent.count, 1)

        // Drop below threshold again (20%): fires again.
        app.checkNotifications(newData: makeSnapshot(life: Bar(current: 20, maximum: 100)))
        XCTAssertEqual(notifier.sent.map(\.type), [.life, .life])
    }

    func testUpdateNotificationRuleClampsThresholdAndPersists() async {
        let store = UserDefaults.createMockDefaults()
        let (app, _, _) = makeApp(defaults: store)

        app.updateNotificationRule(id: "energy_high", enabled: true, threshold: 0)
        XCTAssertEqual(app.notificationRules.first { $0.id == "energy_high" }?.threshold, 1)

        app.updateNotificationRule(id: "energy_high", enabled: true, threshold: 150)
        XCTAssertEqual(app.notificationRules.first { $0.id == "energy_high" }?.threshold, 100)

        app.updateNotificationRule(id: "energy_high", enabled: true, threshold: 75)
        let (reloaded, _, _) = makeApp(defaults: store)
        await reloaded.waitForHydration()
        let rule = reloaded.notificationRules.first { $0.id == "energy_high" }
        XCTAssertEqual(rule?.enabled, true)
        XCTAssertEqual(rule?.threshold, 75)
    }

    // MARK: - Sound propagation & non-overlapping banner sound

    func testPerRuleSoundOverridesGlobalSoundAndDefaultFallsBackToIt() {
        let (app, notifier, _) = makeApp()
        app.alertPreferences.sound = .glass
        app.notificationRules = [
            NotificationRule(id: "energy_full", barType: .energy, threshold: 100, enabled: true, soundName: "Hero"),
            NotificationRule(id: "nerve_full", barType: .nerve, threshold: 100, enabled: true, soundName: "default")
        ]
        app.checkNotifications(newData: makeSnapshot(energy: Bar(current: 50, maximum: 100), nerve: Bar(current: 50, maximum: 100)))
        app.checkNotifications(newData: makeSnapshot(energy: Bar(current: 100, maximum: 100), nerve: Bar(current: 100, maximum: 100)))

        XCTAssertEqual(notifier.sent.first { $0.type == .energy }?.sound, .hero, "per-rule sound wins")
        XCTAssertEqual(notifier.sent.first { $0.type == .nerve }?.sound, .glass, "\"default\" uses the global sound")
    }


    func testSharedSoundPropagatesToNotifierWithoutDuplicatePlayCall() {
        let (app, notifier, _) = makeApp()
        app.alertPreferences.sound = .glass

        // Seed energy below 100%, then fill to 100%.
        app.checkNotifications(newData: makeSnapshot(energy: Bar(current: 50, maximum: 100)))
        app.checkNotifications(newData: makeSnapshot(energy: Bar(current: 100, maximum: 100)))

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .energy)
        XCTAssertEqual(notifier.sent[0].sound, .glass)
        XCTAssertTrue(notifier.sounds.isEmpty, "bar alert must not call notifier.play separately from notifier.send")

        // Selecting .none propagates .none cleanly.
        app.alertPreferences.sound = .none
        app.checkNotifications(newData: makeSnapshot(cooldowns: Cooldowns(drug: 300, medical: 300, booster: 300)))
        app.checkNotifications(newData: makeSnapshot(cooldowns: Cooldowns(drug: 0, medical: 300, booster: 300)))
        XCTAssertEqual(notifier.sent.last?.type, .drugReady)
        XCTAssertEqual(notifier.sent.last?.sound, NotificationSound.none)
    }

    func testNotificationManagerContentSoundAvoidsDefaultOverlap() {
        let noneContent = NotificationManager.immediateContent(title: "T", body: "B", type: .energy, sound: .none)
        XCTAssertNil(noneContent.sound, "None must deliver a silent banner")

        let namedContent = NotificationManager.immediateContent(title: "T", body: "B", type: .energy, sound: .glass)
        XCTAssertNil(namedContent.sound, "Named sounds play via NSSound and must not also set UNNotificationSound.default")

        let defaultContent = NotificationManager.immediateContent(title: "T", body: "B", type: .energy, sound: .default)
        XCTAssertNotNil(defaultContent.sound, "Default sound uses UNNotificationSound.default")

        let scheduledSilent = NotificationManager.scheduledContent(title: "T", body: "B", type: .travelApproaching, sound: .none)
        XCTAssertNil(scheduledSilent.sound, "Scheduled alerts must stay silent when sound is None")
    }
}

// MARK: - Stepped Chain Alert Thresholds, Live Timer & Sound Override

private final class WriteCountingUserDefaults: UserDefaults {
    private(set) var writeCount = 0

    override func set(_ value: Any?, forKey defaultName: String) {
        writeCount += 1
        super.set(value, forKey: defaultName)
    }

    func resetWriteCount() {
        writeCount = 0
    }
}

@MainActor
final class SteppedChainAlertTests: XCTestCase {
    private func makeApp(
        defaults: UserDefaults = .createMockDefaults(),
        clock: TimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000)),
        notifier: RecordingNotifier = RecordingNotifier()
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        return (app, notifier, defaults)
    }

    private func setChain(on app: AppState, timeout: Int, current: Int = 25, max: Int = 100) {
        app.faction.basic = FactionData(
            name: "Test Faction",
            factionId: 1,
            respect: 1000,
            chain: FactionChain(current: current, max: max, timeout: timeout, cooldown: 0)
        )
    }

    private func configureThresholds(on app: AppState, enabledSeconds: Set<Int>) {
        app.alertPreferences.chainThresholds = ChainAlertSetting.defaults.map { setting in
            ChainAlertSetting(
                id: setting.id,
                secondsRemaining: setting.secondsRemaining,
                enabled: enabledSeconds.contains(setting.secondsRemaining)
            )
        }
    }

    func testLegacyAlertPreferencesDecodeChainDefaultsAndUnknownChainSoundFallsBackToNil() throws {
        let legacy = Data("""
        {
            "masterEnabled": true,
            "sound": "Glass",
            "chainExpiringEnabled": true
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertEqual(decoded.chainThresholds, ChainAlertSetting.defaults)
        XCTAssertEqual(decoded.enabledChainThresholds.map(\.secondsRemaining), [60])
        XCTAssertNil(decoded.chainSound)
        XCTAssertNil(decoded.effectiveChainSound)

        let unknownSound = Data("""
        {
            "chainSound": "UnknownFutureSiren"
        }
        """.utf8)
        let decodedUnknown = try JSONDecoder().decode(AlertPreferences.self, from: unknownSound)
        XCTAssertNil(decodedUnknown.chainSound, "unknown chain sound raw value must fall back to nil")
    }

    func testChainAlertSettingTolerantDecodingFallsBackToShippedDefaults() throws {
        let partial = Data(#"[{"id":"chain_60s"},{"id":"chain_30s","enabled":true}]"#.utf8)
        let decoded = try JSONDecoder().decode([ChainAlertSetting].self, from: partial)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0], ChainAlertSetting(id: "chain_60s", secondsRemaining: 60, enabled: true))
        XCTAssertEqual(decoded[1], ChainAlertSetting(id: "chain_30s", secondsRemaining: 30, enabled: true))
    }

    func testChainThresholdsAndSoundOverridePersistAcrossRelaunch() async {
        let store = UserDefaults.createMockDefaults()
        let (firstLaunch, _, _) = makeApp(defaults: store)
        firstLaunch.updateChainThreshold(id: "chain_120s", enabled: true)
        firstLaunch.updateChainThreshold(id: "chain_60s", enabled: false)
        firstLaunch.updateChainThreshold(id: "chain_30s", enabled: true)
        firstLaunch.alertPreferences.chainSound = .hero

        let (secondLaunch, _, _) = makeApp(defaults: store)
        await secondLaunch.waitForHydration()
        XCTAssertEqual(secondLaunch.alertPreferences.enabledChainThresholds.map(\.secondsRemaining), [120, 30])
        XCTAssertEqual(secondLaunch.alertPreferences.chainSound, .hero)
        XCTAssertEqual(secondLaunch.alertPreferences.effectiveChainSound, .hero)
    }

    func testSteppedCountdownFrom130sTo20sFiresExactlyAt120sAnd30sWithSoundOverride() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.sound = .glass
        app.alertPreferences.chainSound = .hero
        configureThresholds(on: app, enabledSeconds: [120, 30])
        setChain(on: app, timeout: baseUnix + 130)

        var firedAtRemaining: [Int] = []
        for step in 0...110 {
            if step > 0 { clock.advance(1) }
            let before = notifier.sent.count
            app.tick()
            if notifier.sent.count > before {
                firedAtRemaining.append(130 - step)
            }
        }

        XCTAssertEqual(firedAtRemaining, [120, 30], "alerts must fire at 120s and 30s without waiting for a poll")
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent.map(\.type), [.chainExpiring, .chainExpiring])
        XCTAssertEqual(notifier.sent.map(\.sound), [.hero, .hero])
        app.liveTimer.stop()
    }

    func testChainAlertFallsBackToGlobalSoundWhenNoOverrideIsSet() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.sound = .ping
        app.alertPreferences.chainSound = nil
        configureThresholds(on: app, enabledSeconds: [60])
        setChain(on: app, timeout: baseUnix + 60)

        app.tick()

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].sound, .ping)
    }

    func testSteppedChainEvaluationUsesServerNowRatherThanLocalWallClock() {
        let localUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(localUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        // Mac clock is 90s behind Torn's server clock.
        app.player.serverClock = ServerClock(offset: 90)
        configureThresholds(on: app, enabledSeconds: [60])

        // On Torn's clock (localUnix + 90), remaining is 65s; on local wall clock it would look like 155s.
        setChain(on: app, timeout: localUnix + 90 + 65)
        app.tick()
        XCTAssertTrue(notifier.sent.isEmpty, "65s remaining on server clock must not alert yet")

        clock.advance(5) // server remaining == 60s
        app.tick()
        XCTAssertEqual(notifier.sent.count, 1, "must fire at 60s remaining on serverNow")
    }

    func testRelaunchMidDangerWindowDoesNotRepeatAlreadyFiredThreshold() async {
        let store = UserDefaults.createMockDefaults()
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))

        let (firstLaunch, firstNotifier, _) = makeApp(defaults: store, clock: clock)
        configureThresholds(on: firstLaunch, enabledSeconds: [120, 30])
        setChain(on: firstLaunch, timeout: baseUnix + 120)
        firstLaunch.tick()
        XCTAssertEqual(firstNotifier.sent.count, 1, "120s threshold fires on first launch")

        // Relaunch 20 seconds later while still below 120s (100s remaining) and above 30s.
        clock.advance(20)
        let (secondLaunch, secondNotifier, _) = makeApp(defaults: store, clock: clock)
        await secondLaunch.waitForHydration()
        setChain(on: secondLaunch, timeout: baseUnix + 120)
        secondLaunch.checkChainNotification(fromPoll: true)
        secondLaunch.tick()
        XCTAssertTrue(secondNotifier.sent.isEmpty, "already-fired 120s threshold must not repeat after relaunch")

        // Counting down to 30s still fires the 30s threshold once.
        clock.advance(70) // remaining == 30s
        secondLaunch.tick()
        XCTAssertEqual(secondNotifier.sent.count, 1, "unfired 30s threshold must still fire after relaunch")
    }

    func testResettingChainTimeoutAboveThresholdsRearmsForNextDrop() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        configureThresholds(on: app, enabledSeconds: [120, 30])
        setChain(on: app, timeout: baseUnix + 125)

        // Drop through 120s and 30s.
        clock.advance(5)  // 120s
        app.tick()
        clock.advance(90) // 30s
        app.tick()
        XCTAssertEqual(notifier.sent.count, 2)

        // Teammate saves the chain back to 300s on the next faction poll.
        setChain(on: app, timeout: Int(clock.now.timeIntervalSince1970) + 300)
        app.checkChainNotification(fromPoll: true)
        XCTAssertEqual(notifier.sent.count, 2, "re-arming above thresholds must stay silent")

        // Drop again through 120s and 30s.
        clock.advance(180) // 120s
        app.tick()
        clock.advance(90)  // 30s
        app.tick()
        XCTAssertEqual(notifier.sent.count, 4, "both thresholds must re-arm and fire on the next drop")
    }

    func testSteadyTickCallsPerformZeroUserDefaultsWrites() {
        let suiteName = "com.mactorn.tests.chainwrites.\(UUID().uuidString)"
        let countingDefaults = WriteCountingUserDefaults(suiteName: suiteName)!
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(defaults: countingDefaults, clock: clock)
        configureThresholds(on: app, enabledSeconds: [120, 30])
        setChain(on: app, timeout: baseUnix + 130)

        // Initial poll seeds latches once.
        app.checkChainNotification(fromPoll: true)
        countingDefaults.resetWriteCount()

        // 9 steady ticks above 120s (129s down to 121s): zero UserDefaults writes.
        for _ in 0..<9 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertEqual(countingDefaults.writeCount, 0, "steady ticks above thresholds must perform zero UserDefaults writes")
        XCTAssertTrue(notifier.sent.isEmpty)

        // Crossing 120s writes the latch transition once and fires the alert.
        clock.advance(1) // 120s
        app.tick()
        XCTAssertEqual(countingDefaults.writeCount, 1, "crossing a threshold must persist the latch transition")
        XCTAssertEqual(notifier.sent.count, 1)

        // Steady ticks remaining inside 120s danger window (119s down to 31s): zero UserDefaults writes.
        countingDefaults.resetWriteCount()
        for _ in 0..<89 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertEqual(countingDefaults.writeCount, 0, "steady ticks inside an already-latched window must perform zero UserDefaults writes")
        XCTAssertEqual(notifier.sent.count, 1)

        // Crossing 30s writes once and fires the second alert.
        clock.advance(1) // 30s
        app.tick()
        XCTAssertEqual(countingDefaults.writeCount, 1)
        XCTAssertEqual(notifier.sent.count, 2)
        app.liveTimer.stop()
    }

    func testSimultaneousThresholdCrossingsCoalesceIntoSingleAlertAndLatchAllCrossedThresholds() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        configureThresholds(on: app, enabledSeconds: [180, 120, 90, 60, 30])

        // Chain appears at 70s remaining (e.g. launch or wake from sleep), crossing 180s, 120s, and 90s at once.
        setChain(on: app, timeout: baseUnix + 70)
        app.checkChainNotification(fromPoll: true)

        XCTAssertEqual(notifier.sent.count, 1, "simultaneous threshold crossings must coalesce into one alert")
        XCTAssertEqual(notifier.sent[0].type, .chainExpiring)
        XCTAssertEqual(notifier.sent[0].identifier, "chainExpiring")
        XCTAssertEqual(notifier.sent[0].body, "Chain timeout in 70 seconds!")

        // Subsequent ticks above 60s must stay silent because 180s, 120s, and 90s are all latched.
        for _ in 0..<9 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertEqual(notifier.sent.count, 1, "all crossed thresholds must stay latched on subsequent ticks")

        // Lower uncrossed thresholds (60s and 30s) still fire once each with the same stable banner identifier.
        clock.advance(1) // 60s
        app.tick()
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].identifier, "chainExpiring")
        XCTAssertEqual(notifier.sent[1].body, "Chain timeout in 60 seconds!")

        clock.advance(30) // 30s
        app.tick()
        XCTAssertEqual(notifier.sent.count, 3)
        XCTAssertEqual(notifier.sent[2].identifier, "chainExpiring")
        XCTAssertEqual(notifier.sent[2].body, "Chain timeout in 30 seconds!")
        app.liveTimer.stop()
    }

    func testSimultaneousCrossingOfAllFiveThresholdsSendsSingleAlertAndStaysSilent() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)
        configureThresholds(on: app, enabledSeconds: [180, 120, 90, 60, 30])

        // Crossing all five thresholds at once (25s remaining).
        setChain(on: app, timeout: baseUnix + 25)
        app.checkChainNotification(fromPoll: true)

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].identifier, "chainExpiring")

        for _ in 0..<5 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertEqual(notifier.sent.count, 1, "all five latched thresholds must stay silent on subsequent ticks")
        app.liveTimer.stop()
    }

    func testChainSoundDefaultOverridesNonDefaultGlobalSoundWhileNilInheritsGlobalSound() async {
        let store = UserDefaults.createMockDefaults()
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(defaults: store, clock: clock)
        app.alertPreferences.sound = .glass
        configureThresholds(on: app, enabledSeconds: [60])

        // nil inherits the global sound (.glass).
        app.alertPreferences.chainSound = nil
        XCTAssertNil(app.alertPreferences.effectiveChainSound)
        setChain(on: app, timeout: baseUnix + 60)
        app.tick()
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].sound, .glass)
        XCTAssertEqual(notifier.sent[0].identifier, "chainExpiring")

        // Re-arm above 60s, then explicitly choose .default (macOS system chime).
        setChain(on: app, timeout: baseUnix + 300)
        app.checkChainNotification(fromPoll: true)
        app.alertPreferences.chainSound = .default
        XCTAssertEqual(app.alertPreferences.effectiveChainSound, .default)

        clock.advance(240) // 60s remaining
        app.tick()
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].sound, .default, ".default chain sound must select system chime instead of inheriting global .glass")

        // Explicit .default persists across relaunch without collapsing to nil.
        let (relaunched, _, _) = makeApp(defaults: store, clock: clock)
        await relaunched.waitForHydration()
        XCTAssertEqual(relaunched.alertPreferences.chainSound, .default)
        XCTAssertEqual(relaunched.alertPreferences.effectiveChainSound, .default)

        // Non-chain alerts continue to omit a fixed banner identifier so NotificationManager assigns a unique UUID.
        app.sendAlert(title: "Drug Ready!", body: "Drug cooldown has ended", type: .drugReady)
        XCTAssertEqual(notifier.sent.count, 3)
        XCTAssertNil(notifier.sent[2].identifier)
        app.liveTimer.stop()
    }
}

// MARK: - Education Completion Alerts and Ready Chip

@MainActor
final class EducationAlertAndReadyChipTests: XCTestCase {
    private func makeApp(
        defaults: UserDefaults = .createMockDefaults(),
        clock: TimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000)),
        notifier: RecordingNotifier = RecordingNotifier()
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        return (app, notifier, defaults)
    }

    private func makeEducationPayload(_ education: EducationStatus) -> UserV2Payload {
        UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .replace(education),
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )
    }

    func testMissingEducationCompleteKeyDecodesToEnabled() throws {
        let legacy = Data(#"{"masterEnabled":true,"virusReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertTrue(decoded.educationCompleteEnabled)
        XCTAssertFalse(decoded.virusReadyEnabled)
    }

    func testEducationCompleteNotificationRoutesToEducationPage() {
        XCTAssertEqual(NotificationType.educationComplete.url, TornLink.education)
    }

    func testEducationCompleteToggleAndMasterMuteGateDelivery() {
        let (app, notifier, _) = makeApp()

        app.alertPreferences.educationCompleteEnabled = false
        app.sendAlert(title: "Education complete", body: "Done", type: .educationComplete)
        XCTAssertTrue(notifier.sent.isEmpty, "educationCompleteEnabled=false must suppress education alert")

        app.sendAlert(title: "OC Ready", body: "Go", type: .ocReady)
        XCTAssertEqual(notifier.sent.map(\.type), [.ocReady], "other alerts must remain unaffected")

        app.alertPreferences.educationCompleteEnabled = true
        app.alertPreferences.masterEnabled = false
        app.sendAlert(title: "Education complete", body: "Done", type: .educationComplete)
        XCTAssertEqual(notifier.sent.count, 1, "masterEnabled=false must suppress education alert")

        app.alertPreferences.masterEnabled = true
        app.sendAlert(title: "Education complete", body: "Done", type: .educationComplete)
        XCTAssertEqual(notifier.sent.map(\.type), [.ocReady, .educationComplete])
    }

    func testLaunchWithNoActiveCourseDoesNotFireFalsePositiveAlert() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)

        app.applyUserV2Payload(makeEducationPayload(EducationStatus(complete: [1, 2], current: nil)))
        XCTAssertTrue(notifier.sent.isEmpty, "launching with current == nil must not alert")

        app.applyUserV2Payload(makeEducationPayload(EducationStatus(complete: [1, 2], current: CurrentEducation(id: nil, until: 0))))
        XCTAssertTrue(notifier.sent.isEmpty, "zero until must not alert")
    }

    func testEducationAlertFiresOnceWhenUntilReachedAndStaysQuietWhenCleared() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)

        // Course active in the future: silent.
        let finishAt = baseUnix + 600
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1],
            current: CurrentEducation(id: 42, until: finishAt)
        )))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Clock reaches finish time while Torn still reports `current`: fires once.
        clock.advance(600)
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1],
            current: CurrentEducation(id: 42, until: finishAt)
        )))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .educationComplete)
        XCTAssertEqual(notifier.sent.first?.title, "Education complete")

        // Repeated poll with same finished course: suppressed.
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1],
            current: CurrentEducation(id: 42, until: finishAt)
        )))
        XCTAssertEqual(notifier.sent.count, 1)

        // Torn clears `current` to nil on the next poll: same epoch, still suppressed.
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(complete: [1, 42], current: nil)))
        XCTAssertEqual(notifier.sent.count, 1)
    }

    func testEducationAlertFiresOnceWhenPriorCourseClearsDirectlyAndRearmsForNextCourse() {
        let baseUnix = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseUnix)))
        let (app, notifier, _) = makeApp(clock: clock)

        // Course 42 is active.
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1],
            current: CurrentEducation(id: 42, until: baseUnix + 300)
        )))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Next poll sees current cleared directly to nil: fires once.
        clock.advance(360)
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(complete: [1, 42], current: nil)))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .educationComplete)

        // Subsequent idle polls stay quiet.
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(complete: [1, 42], current: nil)))
        XCTAssertEqual(notifier.sent.count, 1)

        // Enrolling in course 43 and completing it fires a fresh alert.
        let nextFinish = Int(clock.now.timeIntervalSince1970) + 600
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1, 42],
            current: CurrentEducation(id: 43, until: nextFinish)
        )))
        XCTAssertEqual(notifier.sent.count, 1)

        clock.advance(600)
        app.applyUserV2Payload(makeEducationPayload(EducationStatus(
            complete: [1, 42],
            current: CurrentEducation(id: 43, until: nextFinish)
        )))
        XCTAssertEqual(notifier.sent.count, 2)
    }

    func testReadyNowEducationChipVisibility() {
        let nowUnix = 1_700_000_000
        let now = Date(timeIntervalSince1970: TimeInterval(nowUnix))
        let player = PlayerState()

        // Not loaded yet: hidden.
        let unloaded = NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
        XCTAssertFalse(unloaded.contains(where: { $0.id == "education" }))

        // Active future course: hidden.
        player.education = EducationStatus(complete: [1], current: CurrentEducation(id: 12, until: nowUnix + 600))
        let active = NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
        XCTAssertFalse(active.contains(where: { $0.id == "education" }))

        // Course finished (`until <= now`): shown and targets TornLink.education.
        player.education = EducationStatus(complete: [1], current: CurrentEducation(id: 12, until: nowUnix))
        let finished = NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
        let finishedChip = finished.first(where: { $0.id == "education" })
        XCTAssertEqual(finishedChip?.title, "Education")
        XCTAssertEqual(finishedChip?.url, TornLink.education)

        // No active course (`current == nil`): shown.
        player.education = EducationStatus(complete: [1, 12], current: nil)
        let idle = NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
        XCTAssertTrue(idle.contains(where: { $0.id == "education" && $0.url == TornLink.education }))

        // Hidden via Display preferences: hidden even when idle.
        let hidden = NextUpSection.readyActions(events: [], player: player, hiddenCategories: [.education], now: now)
        XCTAssertFalse(hidden.contains(where: { $0.id == "education" }))
    }

    // MARK: - Unread messages & events alerts

    private func makeNotificationsPayload(messages: Int = 0, events: Int = 0) -> UserV2Payload {
        UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .replace(TornNotifications(messages: messages, events: events)),
            malformedSelections: []
        )
    }

    func testUnreadMessagesAndEventsSeedSilentlyOnFirstLaunchAndAlertOnIncrease() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)

        // First launch with pre-existing unread counts produces zero banner storms.
        app.applyUserV2Payload(makeNotificationsPayload(messages: 2, events: 4))
        XCTAssertTrue(notifier.sent.isEmpty, "first launch must seed unread baselines silently")
        XCTAssertEqual(app.player.notificationCounts?.messages, 2)
        XCTAssertEqual(app.player.notificationCounts?.events, 4)

        // Same counts stay silent.
        clock.advance(30)
        app.applyUserV2Payload(makeNotificationsPayload(messages: 2, events: 4))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Messages increase 2 -> 3 posts one coalesced message banner.
        clock.advance(30)
        app.applyUserV2Payload(makeNotificationsPayload(messages: 3, events: 4))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .newMessage)
        XCTAssertEqual(notifier.sent[0].identifier, NotificationType.newMessage.rawValue)
        XCTAssertEqual(notifier.sent[0].title, "1 new message")
        XCTAssertEqual(notifier.sent[0].body, "You have 3 unread messages in Torn. Click to open Messages.")

        // Events increase 4 -> 7 posts one coalesced event banner showing the new count.
        clock.advance(30)
        app.applyUserV2Payload(makeNotificationsPayload(messages: 3, events: 7))
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].type, .newEvent)
        XCTAssertEqual(notifier.sent[1].identifier, NotificationType.newEvent.rawValue)
        XCTAssertEqual(notifier.sent[1].title, "3 new events")
        XCTAssertEqual(notifier.sent[1].body, "You have 7 unread events in Torn. Click to open Events.")
    }

    func testUnreadCountsReArmAfterDropToZeroAndSeedAfterStalenessWindow() {
        let store = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(defaults: store, clock: clock)

        // Seed at 0, rise 0 -> 1 -> 2.
        app.applyUserV2Payload(makeNotificationsPayload(messages: 0, events: 0))
        app.applyUserV2Payload(makeNotificationsPayload(messages: 1, events: 0))
        app.applyUserV2Payload(makeNotificationsPayload(messages: 2, events: 0))
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent.map(\.identifier), ["newMessage", "newMessage"])

        // Drop 2 -> 0 re-arms, then rise 0 -> 1 fires again.
        app.applyUserV2Payload(makeNotificationsPayload(messages: 0, events: 0))
        XCTAssertEqual(notifier.sent.count, 2)
        app.applyUserV2Payload(makeNotificationsPayload(messages: 1, events: 0))
        XCTAssertEqual(notifier.sent.count, 3)

        // Return after the staleness window seeds silently without posting banners.
        clock.advance(app.notificationCoordinator.stalenessWindow + 60)
        let (relaunched, relaunchedNotifier, _) = makeApp(defaults: store, clock: clock)
        relaunched.applyUserV2Payload(makeNotificationsPayload(messages: 5, events: 3))
        XCTAssertTrue(relaunchedNotifier.sent.isEmpty, "returning after staleness window must seed silently")
    }

    func testDisablingInboxOrMasterTogglesSuppressesBannersWhilePreservingCounts() {
        let (app, notifier, _) = makeApp()
        app.applyUserV2Payload(makeNotificationsPayload(messages: 0, events: 0))

        // Disable New messages only: messages suppressed, events still fire.
        app.alertPreferences.newMessagesEnabled = false
        app.applyUserV2Payload(makeNotificationsPayload(messages: 2, events: 3))
        XCTAssertEqual(notifier.sent.map(\.type), [.newEvent])
        XCTAssertEqual(app.player.notificationCounts?.messages, 2, "Waiting for you counts stay updated")
        XCTAssertEqual(app.player.unreadMessages, 2)

        // Disable New events only: events suppressed, messages fire on next increase.
        app.alertPreferences.newMessagesEnabled = true
        app.alertPreferences.newEventsEnabled = false
        app.applyUserV2Payload(makeNotificationsPayload(messages: 3, events: 5))
        XCTAssertEqual(notifier.sent.map(\.type), [.newEvent, .newMessage])
        XCTAssertEqual(app.player.notificationCounts?.events, 5)

        // Master mute suppresses both while preserving counts.
        app.alertPreferences.newEventsEnabled = true
        app.alertPreferences.masterEnabled = false
        app.applyUserV2Payload(makeNotificationsPayload(messages: 4, events: 6))
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(app.player.notificationCounts?.messages, 4)
        XCTAssertEqual(app.player.notificationCounts?.events, 6)
    }
}

// MARK: - Racing Countdowns, Throttling, and Alerts

@MainActor
final class RacingCountdownAndAlertTests: XCTestCase {
    private func makeApp(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = .createMockDefaults(),
        clock: TimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000)),
        notifier: RecordingNotifier = RecordingNotifier()
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        app.apiKey = "valid_key"
        return (app, notifier, defaults)
    }

    func testAlertPreferencesBackwardCompatibleDecodeAndPersistenceForRacing() async throws {
        let legacy = Data(#"{"masterEnabled":true,"virusReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertTrue(decoded.raceFinishedEnabled)
        XCTAssertFalse(decoded.racingIdleEnabled)
        XCTAssertFalse(decoded.virusReadyEnabled)

        let store = UserDefaults.createMockDefaults()
        let (firstLaunch, _, _) = makeApp(defaults: store)
        firstLaunch.alertPreferences.raceFinishedEnabled = false
        firstLaunch.alertPreferences.racingIdleEnabled = true

        let (secondLaunch, _, _) = makeApp(defaults: store)
        await secondLaunch.waitForHydration()
        XCTAssertFalse(secondLaunch.alertPreferences.raceFinishedEnabled)
        XCTAssertTrue(secondLaunch.alertPreferences.racingIdleEnabled)
    }

    func testRacingAlertTogglesGateNotificationsIndependently() {
        let (app, notifier, _) = makeApp()

        app.alertPreferences.raceFinishedEnabled = false
        app.alertPreferences.racingIdleEnabled = false
        app.sendAlert(title: "Race finished", body: "Done", type: .raceFinished)
        app.sendAlert(title: "Racing idle", body: "Join", type: .racingIdle)
        XCTAssertTrue(notifier.sent.isEmpty)

        app.alertPreferences.raceFinishedEnabled = true
        app.sendAlert(title: "Race finished", body: "Done", type: .raceFinished)
        XCTAssertEqual(notifier.sent.map(\.type), [.raceFinished])

        app.alertPreferences.racingIdleEnabled = true
        app.sendAlert(title: "Racing idle", body: "Join", type: .racingIdle)
        XCTAssertEqual(notifier.sent.map(\.type), [.raceFinished, .racingIdle])
    }

    func testFetchRacingRespects120sThrottleAndRereadsImmediatelyAfterFinish() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockNetworkSession()
        let (app, notifier, _) = makeApp(session: mock, clock: clock)

        // Poll 1 at t=0: active race finishing at t+60.
        try mock.setSuccessResponse(json: [
            "races": [
                ["id": 501, "title": "Mudpit", "status": "in_progress", "schedule": ["end": 1_700_000_060]],
            ],
        ])
        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 1)
        XCTAssertEqual(app.player.racing?.activeRace?.id, 501)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Poll 2 at t+30: race still running => skipped with 0 network calls.
        clock.advance(30)
        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 1)

        // Poll 3 at t+65 (< 120s minimumInterval, but finish timestamp passed) => re-reads immediately!
        clock.advance(35)
        try mock.setSuccessResponse(json: [
            "races": [
                ["id": 501, "title": "Mudpit", "status": "finished", "schedule": ["end": 1_700_000_060]],
            ],
        ])
        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 2)
        XCTAssertTrue(app.player.racing?.isIdle == true)
        XCTAssertEqual(notifier.sent.map(\.type), [.raceFinished])

        // Poll 4 at t+120 (55s after poll 3, < 120s) while idle => throttled.
        clock.advance(55)
        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 2)

        // Poll 5 at t+190 (125s after poll 3, >= 120s) while idle => allowed, no duplicate alert.
        clock.advance(70)
        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 3)
        XCTAssertEqual(notifier.sent.map(\.type), [.raceFinished])
    }

    func testRacingIdleAlertFiresOnTransitionWhenRaceFinishedDisabled() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier, _) = makeApp(clock: clock)
        app.alertPreferences.raceFinishedEnabled = false
        app.alertPreferences.racingIdleEnabled = true

        // First sight active -> seeds false.
        app.applyRacingStatus(RacingStatus(activeRace: ActiveRace(id: 10, title: "Parkland", finishesAt: 1_700_000_300)))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Transitions to idle -> fires .racingIdle once.
        clock.advance(310)
        app.applyRacingStatus(RacingStatus(activeRace: nil))
        XCTAssertEqual(notifier.sent.map(\.type), [.racingIdle])

        // Staying idle does not re-alert.
        app.applyRacingStatus(RacingStatus(activeRace: nil))
        XCTAssertEqual(notifier.sent.map(\.type), [.racingIdle])
    }

    func testCustomKeyWithoutRacesSkipsRacingEndpointWithZeroErrorBanner() async throws {
        let mock = MockNetworkSession()
        let (app, _, _) = makeApp(session: mock)
        let keyInfoJSON: [String: Any] = [
            "info": [
                "access": ["level": 3, "type": "Custom", "faction": false, "company": false],
                "user": ["id": 42, "faction_id": NSNull(), "company_id": NSNull()],
                "selections": [
                    "user": ["bars", "cooldowns"],
                    "faction": [],
                    "market": [],
                    "property": [],
                    "torn": [],
                    "racing": [],
                    "forum": [],
                    "key": ["info"],
                    "company": [],
                ],
            ],
        ]
        let keyInfo = try JSONDecoder().decode(
            TornKeyInfo.Response.self,
            from: try JSONSerialization.data(withJSONObject: keyInfoJSON)
        ).info
        app.requester.adopt(keyInfo, at: app.time.now)

        await app.fetchRacingIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/races"), 0)
        XCTAssertNil(app.player.racing)
        XCTAssertNil(app.errorMsg)
    }

    func testActiveRaceAppearsInMenuBarNextEventAndWidgetSnapshot() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, _, _) = makeApp(clock: clock)
        defer { app.liveTimer.stop() }
        app.menuBarNextEventEnabled = true
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":150,"maximum":150},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now
        app.applyRacingStatus(RacingStatus(activeRace: ActiveRace(id: 88, title: "Mudpit", finishesAt: 1_700_000_300)))

        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .racing, seconds: 300))

        let widget = try XCTUnwrap(app.makeWidgetSnapshot())
        let raceEvent = try XCTUnwrap(widget.events.first { $0.id == NextActionCategory.racing.rawValue })
        XCTAssertEqual(raceEvent.title, "Race finishes")
        XCTAssertEqual(raceEvent.symbol, "flag.checkered")
    }
}

// MARK: - Launch Lifecycle

@MainActor
final class LaunchBackgroundServicesTests: XCTestCase {
    private func makeWidgetDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeApp(
        apiKey: String?,
        session: MockNetworkSession = MockNetworkSession(),
        notifier: RecordingNotifier = RecordingNotifier(),
        clock: TimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000)),
        widgetStore: WidgetSnapshotStore? = nil
    ) -> AppState {
        let defaults = UserDefaults.createMockDefaults()
        let account = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: true
        )
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: account,
            notifier: notifier
        )
        app.widgetStore = widgetStore
        return app
    }

    func testStartBackgroundServicesActivatesTimersPreservesWidgetsAndRunsLaunchTasks() async throws {
        let directory = try makeWidgetDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        try store.write(.preview)

        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        let notifier = RecordingNotifier()
        let app = makeApp(apiKey: "valid_key", session: mock, notifier: notifier, widgetStore: store)
        defer {
            app.widgetPublicationTask?.cancel()
            app.stopPolling()
            app.stopForumPolling()
            app.stopStakeoutPolling()
        }
        var widgetReloads = 0
        app.reloadWidgetTimelines = { widgetReloads += 1 }
        app.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: true)
        ]

        app.startBackgroundServices()

        XCTAssertTrue(app.pollTimer.isRunning, "launch startup must activate main polling timer without mounting ContentView")
        XCTAssertTrue(app.forumTimer.isRunning, "launch startup must activate forum polling timer")
        XCTAssertTrue(app.stakeoutTimer.isRunning, "launch startup must activate stakeout polling timer when targets exist")
        XCTAssertEqual(store.read(), .preview, "authenticated launch must preserve persisted widget snapshot")
        XCTAssertEqual(widgetReloads, 0, "authenticated launch must not clear widgets before first poll refreshes them")

        await app.backgroundServicesTask?.value
        await app.updateCheckTask?.value

        XCTAssertEqual(notifier.permissionRequestCount, 1, "launch startup must request notification permission once")
        XCTAssertEqual(
            mock.seenURLs.filter { $0.host == "api.github.com" }.count,
            1,
            "launch startup must check for app updates once"
        )
    }

    func testStartBackgroundServicesWithEmptyAPIKeyClearsWidgetsAndAvoidsNetwork() async throws {
        let directory = try makeWidgetDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        try store.write(.preview)

        let mock = MockNetworkSession()
        let notifier = RecordingNotifier()
        let app = makeApp(apiKey: nil, session: mock, notifier: notifier, widgetStore: store)
        defer {
            app.stopPolling()
            app.stopForumPolling()
            app.stopStakeoutPolling()
        }
        var widgetReloads = 0
        app.reloadWidgetTimelines = { widgetReloads += 1 }

        app.startBackgroundServices()
        await settle()

        XCTAssertNil(store.read(), "first-run launch with empty apiKey must clear stale widget snapshot")
        XCTAssertEqual(widgetReloads, 1)
        XCTAssertFalse(app.pollTimer.isRunning)
        XCTAssertFalse(app.forumTimer.isRunning)
        XCTAssertFalse(app.stakeoutTimer.isRunning)
        XCTAssertNil(app.errorMsg)
        XCTAssertEqual(notifier.permissionRequestCount, 0)
        XCTAssertTrue(mock.seenURLs.isEmpty, "empty apiKey launch must not issue network requests")
    }

    func testStartBackgroundServicesIsIdempotentAcrossRepeatedInvocations() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: TornAPIFixtures.validFullResponse())
        let notifier = RecordingNotifier()
        let app = makeApp(apiKey: "valid_key", session: mock, notifier: notifier, clock: clock)
        defer {
            app.stopPolling()
            app.stopForumPolling()
            app.stopStakeoutPolling()
        }
        app.requester.testKeyInfo = TornKeyInfo.testFixture()
        app.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: true)
        ]

        app.startBackgroundServices()
        await app.backgroundServicesTask?.value
        await app.updateCheckTask?.value
        let settledFirstPoll = await eventually {
            app.player.lastUpdated != nil && app.lastForumFetchAt != nil && app.lastStakeoutFetchAt != nil
        }
        XCTAssertTrue(settledFirstPoll, "initial launch startup should complete its first poll cycle")

        let userPollsBefore = mock.userPollCount
        let updateChecksBefore = mock.seenURLs.filter { $0.host == "api.github.com" }.count
        let stakeoutCallsBefore = mock.seenURLs.filter { $0.path.hasSuffix("/profile") }.count

        app.startBackgroundServices()
        app.startBackgroundServices()
        await app.backgroundServicesTask?.value
        await app.updateCheckTask?.value
        await settle()

        XCTAssertTrue(app.pollTimer.isRunning)
        XCTAssertTrue(app.forumTimer.isRunning)
        XCTAssertTrue(app.stakeoutTimer.isRunning)
        XCTAssertEqual(notifier.permissionRequestCount, 1, "repeated startup calls must not re-request permission")
        XCTAssertEqual(
            mock.seenURLs.filter { $0.host == "api.github.com" }.count,
            updateChecksBefore,
            "repeated startup calls must not trigger duplicate update checks"
        )
        XCTAssertEqual(mock.userPollCount, userPollsBefore, "repeated startup calls within debounce window must not re-poll")
        XCTAssertEqual(
            mock.seenURLs.filter { $0.path.hasSuffix("/profile") }.count,
            stakeoutCallsBefore,
            "repeated startup calls within debounce window must not re-poll stakeouts"
        )
    }

    func testStartBackgroundServicesRespectsHaltedAccount() async {
        let mock = MockNetworkSession()
        let notifier = RecordingNotifier()
        let app = makeApp(apiKey: "valid_key", session: mock, notifier: notifier)
        defer {
            app.stopPolling()
            app.stopForumPolling()
            app.stopStakeoutPolling()
        }
        app.keyHalted = true
        app.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: true)
        ]

        app.startBackgroundServices()
        await app.backgroundServicesTask?.value

        XCTAssertFalse(app.pollTimer.isRunning)
        XCTAssertFalse(app.forumTimer.isRunning)
        XCTAssertFalse(app.stakeoutTimer.isRunning)
    }
}

// MARK: - Property Rent Expiry Alerts

@MainActor
final class PropertyRentAlertTests: XCTestCase {
    private func makeApp(
        defaults: UserDefaults = .createMockDefaults(),
        notifier: RecordingNotifier = RecordingNotifier(),
        clock: TimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )
        return (app, notifier, defaults)
    }

    private func emptyResponse() throws -> TornResponse {
        try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
    }

    func testAlertPreferencesTolerantDecodingAndLeadDaysValidation() throws {
        let legacyJSON = Data(#"{"masterEnabled":true,"cityBankReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertTrue(decoded.propertyRentExpiringEnabled)
        XCTAssertEqual(decoded.propertyRentLeadDays, 3)
        XCTAssertFalse(decoded.propertyRentIncludeTenants)
        XCTAssertFalse(decoded.cityBankReadyEnabled)

        let invalidLeadJSON = Data(#"{"propertyRentExpiringEnabled":false,"propertyRentLeadDays":5,"propertyRentIncludeTenants":true}"#.utf8)
        let normalized = try JSONDecoder().decode(AlertPreferences.self, from: invalidLeadJSON)
        XCTAssertFalse(normalized.propertyRentExpiringEnabled)
        XCTAssertEqual(normalized.propertyRentLeadDays, 3)
        XCTAssertTrue(normalized.propertyRentIncludeTenants)

        let validLeadJSON = Data(#"{"propertyRentLeadDays":7}"#.utf8)
        let validDecoded = try JSONDecoder().decode(AlertPreferences.self, from: validLeadJSON)
        XCTAssertEqual(validDecoded.propertyRentLeadDays, 7)
    }

    func testPropertyRentExpiryAlertFiresOncePerPropertyAndDayAcrossPollsAndRelaunch() throws {
        let defaults = UserDefaults.createMockDefaults()
        let (app, notifier, _) = makeApp(defaults: defaults)
        let response = try emptyResponse()
        let twoDaysLeft = [
            PropertyInfo(
                id: 501,
                propertyType: "Private Island",
                status: "Rented from Alice",
                rented: true,
                rentDaysLeft: 2
            )
        ]

        // Poll 1: enters threshold (2 <= 3) -> fires once.
        app.checkNotifications(newData: response, properties: twoDaysLeft)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .propertyRentExpiring)
        XCTAssertEqual(notifier.sent[0].identifier, "propertyRent.501")
        XCTAssertTrue(notifier.sent[0].body.contains("Private Island"))
        XCTAssertTrue(notifier.sent[0].body.contains("2 days"))

        // Poll 2: repeated fast poll with same rentDaysLeft -> suppressed.
        app.checkNotifications(newData: response, properties: twoDaysLeft)
        XCTAssertEqual(notifier.sent.count, 1)

        // Relaunch with same UserDefaults while still at 2 days left -> still suppressed.
        let relaunchNotifier = RecordingNotifier()
        let (relaunchedApp, _, _) = makeApp(defaults: defaults, notifier: relaunchNotifier)
        relaunchedApp.checkNotifications(newData: response, properties: twoDaysLeft)
        XCTAssertTrue(relaunchNotifier.sent.isEmpty)

        // Next day: drops to 1 day left -> fires once for new day epoch.
        let oneDayLeft = [
            PropertyInfo(
                id: 501,
                propertyType: "Private Island",
                status: "Rented from Alice",
                rented: true,
                rentDaysLeft: 1
            )
        ]
        relaunchedApp.checkNotifications(newData: response, properties: oneDayLeft)
        XCTAssertEqual(relaunchNotifier.sent.count, 1)
        XCTAssertTrue(relaunchNotifier.sent[0].body.contains("1 day"))

        // Lease renewed above threshold -> clears epoch so next cycle re-alerts at 1 day left.
        let renewed = [
            PropertyInfo(
                id: 501,
                propertyType: "Private Island",
                status: "Rented from Alice",
                rented: true,
                rentDaysLeft: 30
            )
        ]
        relaunchedApp.checkNotifications(newData: response, properties: renewed)
        XCTAssertEqual(relaunchNotifier.sent.count, 1)

        relaunchedApp.checkNotifications(newData: response, properties: oneDayLeft)
        XCTAssertEqual(relaunchNotifier.sent.count, 2)
    }

    func testPropertyRentExpiryRespectsTenantToggleAndMasterAndFeatureSwitches() throws {
        let (app, notifier, _) = makeApp()
        let response = try emptyResponse()
        let tenantLease = [
            PropertyInfo(
                id: 702,
                propertyType: "Mansion",
                status: "Owned by you and rented to Bob",
                rented: true,
                rentDaysLeft: 2
            )
        ]

        // Tenant lease ignored by default.
        app.checkNotifications(newData: response, properties: tenantLease)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Opting into tenant leases alerts once.
        app.alertPreferences.propertyRentIncludeTenants = true
        app.alertPreferences.sound = .glass
        app.checkNotifications(newData: response, properties: tenantLease)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .propertyRentExpiring)
        XCTAssertEqual(notifier.sent[0].sound, .glass)
        XCTAssertTrue(notifier.sent[0].body.contains("Mansion"))

        // Master toggle or feature toggle off suppresses alerts without consuming epochs.
        let ownLease = [
            PropertyInfo(
                id: 703,
                propertyType: "Private Island",
                status: "Rented from Carol",
                rented: true,
                rentDaysLeft: 1
            )
        ]
        app.alertPreferences.propertyRentExpiringEnabled = false
        app.checkNotifications(newData: response, properties: ownLease)
        XCTAssertEqual(notifier.sent.count, 1)

        app.alertPreferences.propertyRentExpiringEnabled = true
        app.alertPreferences.masterEnabled = false
        app.checkNotifications(newData: response, properties: ownLease)
        XCTAssertEqual(notifier.sent.count, 1)

        app.alertPreferences.masterEnabled = true
        app.checkNotifications(newData: response, properties: ownLease)
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].identifier, "propertyRent.703")
    }
}

@MainActor
final class MissionPollingAndAlertsTests: XCTestCase {
    private func makeApp(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = UserDefaults.createMockDefaults(),
        clock: MutableTimeSource = MutableTimeSource(Date(timeIntervalSince1970: 1_780_000_000)),
        notifier: RecordingNotifier = RecordingNotifier()
    ) -> (AppState, RecordingNotifier, UserDefaults) {
        let app = AppState(
            session: session,
            defaults: defaults,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )
        app.apiKey = "test-missions-key"
        return (app, notifier, defaults)
    }

    func testAlertPreferencesTolerantDecodingForMissionSettings() throws {
        let legacyJSON = Data(#"{"masterEnabled":true}"#.utf8)
        let legacy = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertTrue(legacy.missionExpiringEnabled)
        XCTAssertEqual(legacy.missionExpiringLeadHours, [24, 6, 1])
        XCTAssertTrue(legacy.missionContractLimitEnabled)
        XCTAssertTrue(legacy.missionRewardExpiringEnabled)

        let emptyChipsJSON = Data(#"{"missionExpiringLeadHours":[]}"#.utf8)
        let emptyChips = try JSONDecoder().decode(AlertPreferences.self, from: emptyChipsJSON)
        XCTAssertEqual(emptyChips.missionExpiringLeadHours, [])
        XCTAssertEqual(emptyChips.effectiveMissionExpiringLeadHours, [])

        let noisyJSON = Data(#"{"missionExpiringLeadHours":[1,99,24,1,6]}"#.utf8)
        let normalized = try JSONDecoder().decode(AlertPreferences.self, from: noisyJSON)
        XCTAssertEqual(normalized.missionExpiringLeadHours, [24, 6, 1])
    }

    func testFetchMissionsRespects300sThrottleAndRereadsOnceAfterExpiry() async throws {
        let now = 1_780_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(now)))
        let mock = MockNetworkSession()
        let (app, _, _) = makeApp(session: mock, clock: clock)

        // Poll 1 at t=0: accepted contract expiring at t+120.
        try mock.setSuccessResponse(json: [
            "missions": [
                "credits": 25,
                "givers": [
                    [
                        "id": 1,
                        "name": "Duke",
                        "contracts": [
                            ["title": "Undercover", "status": "Accepted", "expires_at": now + 120],
                        ],
                    ],
                ],
                "rewards": [],
            ],
        ])
        await app.fetchMissionsIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/missions"), 1)
        XCTAssertEqual(app.player.missions?.credits, 25)

        // Poll 2 at t+60 (< 300s, contract still active) -> throttled.
        clock.advance(60)
        await app.fetchMissionsIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/missions"), 1)

        // Poll 3 at t+125 (< 300s, but expiry passed) -> forces immediate re-read once.
        clock.advance(65)
        try mock.setSuccessResponse(json: [
            "missions": [
                "credits": 25,
                "givers": [
                    [
                        "id": 1,
                        "name": "Duke",
                        "contracts": [
                            ["title": "Undercover", "status": "Failed", "expires_at": now + 120],
                        ],
                    ],
                ],
                "rewards": [],
            ],
        ])
        await app.fetchMissionsIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/missions"), 2)

        // Poll 4 at t+200 (75s after poll 3, < 300s) -> throttled again.
        clock.advance(75)
        await app.fetchMissionsIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/missions"), 2)

        // Poll 5 at t+430 (305s after poll 3, >= 300s) -> due again.
        clock.advance(230)
        await app.fetchMissionsIfNeeded()
        XCTAssertEqual(mock.requests(to: "/v2/user/missions"), 3)
    }

    func testMissionAlertsDeduplicateAcrossPollsAndStepThroughExpiryCheckpoints() {
        let now = 1_779_926_400 // 00:00 TCT: the contract-limit alert repeats daily, keep every step in one day
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(now)))
        let defaults = UserDefaults.createMockDefaults()
        let (app, notifier, _) = makeApp(defaults: defaults, clock: clock)

        let expiresAt = now + 20 * 3_600 // 20h left -> crosses 24h checkpoint
        let rewardExpiresAt = now + 10 * 3_600 // 10h left -> within 24h window
        let missions = UserMissions(
            credits: 50,
            givers: [
                MissionGiver(id: 1, name: "Duke", contracts: [
                    MissionContract(title: "Undercover", status: "Accepted", expiresAt: expiresAt),
                    MissionContract(title: "Shakedown", status: "Available"),
                    MissionContract(title: "Hired Muscle", status: "Available"),
                ]),
            ],
            rewards: [
                MissionReward(
                    type: "Item",
                    details: MissionRewardDetails(id: 367, name: "Book : Ugly Energy", amount: 1),
                    cost: 1_200,
                    expiresAt: rewardExpiresAt
                ),
            ]
        )

        // Poll 1: fires 24h contract expiry, daily contract limit, and expiring reward.
        app.applyMissions(missions)
        XCTAssertEqual(notifier.sent.map(\.type), [.missionExpiring, .missionContractLimit, .missionRewardExpiring])

        // Poll 2 (5 minutes later): all 3 deduplicated -> 0 new alerts.
        clock.advance(300)
        app.applyMissions(missions)
        XCTAssertEqual(notifier.sent.count, 3)

        // Advance to 5h left (crosses 6h checkpoint) -> fires only the 6h missionExpiring alert.
        clock.advance(15 * 3_600 - 300)
        app.applyMissions(missions)
        XCTAssertEqual(notifier.sent.count, 4)
        XCTAssertEqual(notifier.sent.last?.type, .missionExpiring)

        // Advance to 45m left (crosses 1h checkpoint) -> fires only the 1h missionExpiring alert.
        clock.advance(4 * 3_600 + 900)
        app.applyMissions(missions)
        XCTAssertEqual(notifier.sent.count, 5)
        XCTAssertEqual(notifier.sent.last?.type, .missionExpiring)
    }

    func testMissionAlertsRespectFeatureAndMasterTogglesWithoutConsumingEpochs() {
        let now = 1_780_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(now)))
        let (app, notifier, _) = makeApp(clock: clock)

        let missions = UserMissions(
            credits: 10,
            givers: [
                MissionGiver(id: 1, name: "Duke", contracts: [
                    MissionContract(title: "Undercover", status: "Accepted", expiresAt: now + 3_000),
                    MissionContract(title: "Shakedown", status: "Available"),
                    MissionContract(title: "Hired Muscle", status: "Available"),
                ]),
            ],
            rewards: [
                MissionReward(
                    type: "Item",
                    details: MissionRewardDetails(id: 99, name: "Mod", amount: 1),
                    cost: 100,
                    expiresAt: now + 3_600
                ),
            ]
        )

        // All mission toggles off -> nothing fires.
        app.alertPreferences.missionExpiringEnabled = false
        app.alertPreferences.missionContractLimitEnabled = false
        app.alertPreferences.missionRewardExpiringEnabled = false
        app.applyMissions(missions)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Re-enable all -> fires cleanly since epochs were not consumed.
        app.alertPreferences.missionExpiringEnabled = true
        app.alertPreferences.missionContractLimitEnabled = true
        app.alertPreferences.missionRewardExpiringEnabled = true
        app.applyMissions(missions)
        XCTAssertEqual(notifier.sent.map(\.type), [.missionExpiring, .missionContractLimit, .missionRewardExpiring])
    }
}
